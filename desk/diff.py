"""作業フォルダの変更（git）を読み、ファイルと行に分ける。書き換える git の操作はしない。"""
import os, re, subprocess

MOST_LINES = 3000      # 全体で見せる行の上限
FILE_LINES = 600       # 1ファイルで見せる行の上限
NEW_FILE = 100 * 1024  # 中身を見せる新規ファイルの大きさの上限
HUNK = re.compile(r"^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@(.*)$")


class NotGit(Exception):
    pass


def git(cwd, *args):
    done = subprocess.run(["git", "-C", cwd, *args], capture_output=True, text=True, timeout=15, errors="replace")
    if done.returncode:
        raise subprocess.CalledProcessError(done.returncode, args, done.stdout, done.stderr)
    return done.stdout


def parse(text):
    """unified diff を [{path, status, hunks: [{header, lines: [{kind, text, old, new}]}], cut}] にする。"""
    files, current, hunk, old, new = [], None, None, 0, 0
    for line in text.splitlines():
        if line.startswith("diff --git "):
            m = re.match(r"diff --git a/(.*) b/(.*)$", line)
            current = {"path": m.group(2) if m else line[11:], "status": "変更", "hunks": [], "cut": False, "count": 0}
            files.append(current)
            hunk = None
        elif current is None:
            continue
        elif line.startswith("new file mode"):
            current["status"] = "新規"
        elif line.startswith("deleted file mode"):
            current["status"] = "削除"
        elif line.startswith("rename to "):
            current["status"] = "名前を変更"
        elif line.startswith("Binary files"):
            current["status"] += "（バイナリ）"
        elif HUNK.match(line):
            m = HUNK.match(line)
            old, new = int(m.group(1)), int(m.group(2))
            hunk = {"header": line, "lines": []}
            current["hunks"].append(hunk)
        elif hunk is not None and line[:1] in ("+", "-", " ") and not line.startswith(("+++ ", "--- ")):
            if current["count"] >= FILE_LINES:
                current["cut"] = True
                continue
            kind = line[0]
            hunk["lines"].append({"kind": kind, "text": line[1:], "old": old if kind != "+" else None,
                                  "new": new if kind != "-" else None})
            current["count"] += 1
            old += kind != "+"
            new += kind != "-"
    return files


def untracked(cwd):
    """git に入っていない新しいファイル。小さな文字のファイルは中身も足す。"""
    found = []
    for path in git(cwd, "ls-files", "--others", "--exclude-standard", "-z").split("\0"):
        if not path:
            continue
        item = {"path": path, "status": "新規（未追加）", "hunks": [], "cut": False, "count": 0}
        full = os.path.join(cwd, path)
        try:
            if os.path.getsize(full) <= NEW_FILE:
                with open(full, encoding="utf-8") as f:
                    lines = f.read().splitlines()
                item["hunks"] = [{"header": "", "lines": [{"kind": "+", "text": l, "old": None, "new": i + 1}
                                                          for i, l in enumerate(lines[:FILE_LINES])]}]
                item["cut"], item["count"] = len(lines) > FILE_LINES, min(len(lines), FILE_LINES)
            else:
                item["status"] += "（大きいので中身は出さない）"
        except (OSError, UnicodeDecodeError):
            item["status"] += "（文字のファイルではない）"
        found.append(item)
    return found


def changes(cwd):
    try:
        root = git(cwd, "rev-parse", "--show-toplevel").strip()
    except (subprocess.CalledProcessError, OSError):
        raise NotGit("git で管理していないフォルダです")
    try:
        text = git(root, "diff", "HEAD", "--no-color", "--no-ext-diff", "-U3")
    except subprocess.CalledProcessError:  # まだ commit がない
        text = git(root, "diff", "--cached", "--no-color", "--no-ext-diff", "-U3") + git(root, "diff", "--no-color", "--no-ext-diff", "-U3")
    files = parse(text) + untracked(root)
    total = 0
    for f in files:
        if total >= MOST_LINES:
            f["hunks"], f["cut"] = [], True
        total += f["count"]
    branch = git(root, "branch", "--show-current").strip()
    return {"root": root, "branch": branch, "files": files}

