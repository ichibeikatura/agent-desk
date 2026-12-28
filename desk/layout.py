"""ペインの画面を、読みやすい形に整える（見せるときだけ。画面の見分けや選択肢の読み取りは、整える前の画面でする）。

Claude Code は、ペインの幅に収まらない行に自分で改行を入れ、続きの行を字下げして描く
（2026-10-24 実測、Claude Code v2.1.310 / zellij 0.45.1、320 桁のペイン。zellij-send から移した）:

  本文  「⏺ 」や空白2つで始まる段落は 320 桁で切れ、続きの行は同じ桁まで字下げして始まる。日本語は桁いっぱい
        （全角が入らなければ 319 桁）まで詰めて切る。英文は単語の切れ目で切り、切れ目の空白は消える
  差分  行番号の欄（「      416 」）と記号（- +）のあとが、ペイン幅 − 7 桁（313 桁）で、単語に関係なく切れる。
        続きの行は行番号の欄を空白にして記号を付け直す。切れ目の空白は前の行の末尾に残るので、行末の空白を削った
        画面からは消えて見える

そのまま見せると、窓の幅での折り返しと混ざって文の途中で行が変わるので、つなぎ直す。
"""
import re, unicodedata

DIFF_MARGIN = 7  # 差分の行が切れる桁の、ペイン幅からの差（320 桁のほかでは確かめていない）
FULL_RULE = re.compile(r"^─+( .* ─+)?$")  # ペインの幅いっぱいの罫線。会話に名前が付いていれば、右端に名前が入る
STOP = re.compile(r"[─━│┃┌┐└┘├┤┬┴┼╭╮╯╰⎿❯⏵✻✶✽✳✢✔☐☒]")  # これがある行は本文の段落ではない（表・枠・道具の出力・入力欄）


def char_width(c):
    return 0 if unicodedata.category(c) in ("Mn", "Me", "Cf") else 2 if unicodedata.east_asian_width(c) in "WF" else 1


def width(text):
    """zellij の数え方（あいまいな幅の字は1桁）での桁数。"""
    return sum(map(char_width, text))


def kind_of(line):
    """折り返しの続きを持ちうる行なら、その形。差分なら ("diff", 行番号の欄の桁数, 記号)、段落なら ("prose", 字下げ)。"""
    diff = re.match(r"( +[0-9]+ )([-+ ])", line)
    if diff:
        return "diff", len(diff.group(1)), diff.group(2)
    if STOP.search(line[2:] if line.startswith("⏺ ") else line):
        return None
    if line.startswith("⏺ "):
        return "prose", 2
    indent = len(line) - len(line.lstrip(" "))
    return ("prose", indent) if indent and line.strip() else None


def continued(kind, before, line, pane):
    """line が before（形は kind）の続きなら、つなぐ文字列。続きでなければ None。"""
    if kind[0] == "diff":
        _, gutter, mark = kind
        limit, used = pane - DIFF_MARGIN, width(before)
        if used < limit - 1 or len(line) <= gutter + 1 or not line.startswith(" " * gutter + mark):
            return None
        rest = line[gutter + 1:]
        # 足りない桁は、行末から削られた切れ目の空白。全角が入らずに余った1桁は空白ではない
        return " " * max(0, limit - used - (1 if char_width(rest[0]) == 2 else 0)) + rest
    rest = line.lstrip(" ")
    if not rest or len(line) - len(rest) != kind[1] or STOP.search(line):
        return None
    used = width(before)
    if 2 in (char_width(before[-1]), char_width(rest[0])):  # 日本語は桁いっぱいまで詰めて切る
        return rest if used >= pane - 1 else None
    # 英文は、次の単語が前の行に入りきらなかったときだけ続き。桁いっぱいなら、長い単語を途中で切ったもの
    if used + 1 + width(rest.split(" ")[0]) <= pane:
        return None
    return rest if used >= pane else " " + rest


def joined(screen):
    """ペインの幅で入った改行をつなぎ直す。幅は入力欄の罫線で知る（なければ、そのまま返す）。"""
    lines = screen.split("\n")
    pane = max([width(line) for line in lines if FULL_RULE.match(line)] or [0])
    if not pane:
        return screen
    out, kind, before = [], None, ""
    for line in lines:
        more = continued(kind, before, line, pane) if out and kind and before and line else None
        if more is None:
            out.append(line)
            kind = kind_of(line) if line else None
        else:
            out[-1] += more
        before = line
    return "\n".join(out)


def readable(screen, ready):
    """画面に出す形。左の余白2桁（Claude Code は ⏺ だけを0桁目に置く）は、入力待ちの画面だけで詰める
    （質問や一覧の画面では、❯ の行だけ字下げが違うので、詰めるとずれる）。"""
    screen = joined(screen)
    return re.sub(r"(?m)^  ", "", screen) if ready else screen
