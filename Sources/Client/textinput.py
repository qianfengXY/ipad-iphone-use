"""Non-ASCII text entry for the iPad over the US-layout HID keyboard.

Two routes, both verified on screen:
  * clipboard: put the text on the Mac pasteboard (pbcopy) and press Cmd-V on the iPad.
    Works only when Universal Clipboard (Handoff, same Apple Account) carries it across.
    Verified by OCR; the user's previous Mac clipboard text is restored afterwards.
  * pinyin: switch the iPad to Simplified Pinyin (Ctrl-Space), type the pinyin of each
    chunk, read the numbered candidate row by OCR and press the number of the candidate
    that matches the target exactly ("=" shows more rows, Esc cancels a composition).
The iPad is always left in the English (ABC) input source, which the ASCII path relies on.
"""
import difflib
import json
import os
import re
import subprocess
import time
import unicodedata
from pathlib import Path

from app_runtime import BundledApp

CLIENT = Path(__file__).resolve().parent
BUNDLE = BundledApp.from_client_directory(CLIENT)
RUN = BUNDLE.run if BUNDLE else CLIENT.parents[1] / ".build/m0/run"
STATE = RUN / "textinput.json"
ASCII_OK = set(chr(c) for c in range(32, 127)) | {"\n", "\t"}
# Full-width punctuation produced by the ASCII key while the pinyin source is active and idle.
PINYIN_PUNCT = {"，": ",", "。": ".", "！": "!", "？": "?", "：": ":", "；": ";", "、": "\\",
                "（": "(", "）": ")", "《": "<", "》": ">", "【": "[", "】": "]", "…": "^", "—": "_"}
CJK = re.compile(r"[㐀-䶿一-鿿豈-﫿]")
CAND = re.compile(r"([1-9])\s*([^\s\d<>|﹀∨^]+)")
ACTION_OPS = {"move", "click", "long_press", "drag", "scroll", "type", "key", "home", "app_switcher", "open_app", "tap_text"}
UTF8 = dict(os.environ, LANG="en_US.UTF-8", LC_ALL="en_US.UTF-8")


class TextInputError(ValueError):
    def __init__(self, code, message):
        self.code = code
        super().__init__(message)


def is_ascii(text):
    return all(ch in ASCII_OK for ch in text)


def _state():
    try:
        return json.loads(STATE.read_text())
    except Exception:
        return {}


def _save_state(**values):
    data = _state()
    data.update(values)
    try:
        STATE.write_text(json.dumps(data, ensure_ascii=False))
    except OSError:
        pass


def _previous_paste(session, state):
    identity = (session.profile or {}).get("deviceID")
    return state.get("lastPasted", "") if identity and state.get("lastPastedDeviceID") == identity else ""


def _remember_paste(session, text):
    identity = (session.profile or {}).get("deviceID")
    if identity:
        _save_state(lastPasted=text, lastPastedDeviceID=identity)


# ---------------------------------------------------------------- pinyin lookup
_JXA = r'''
ObjC.import("Foundation");
function run(argv) {
  var items = JSON.parse(argv[0]), out = [];
  for (var i = 0; i < items.length; i++) {
    var s = $(items[i]).stringByApplyingTransformReverse($.NSStringTransformMandarinToLatin, false);
    out.push(ObjC.unwrap(s));
  }
  return JSON.stringify(out);
}
'''


def _latin(items):
    proc = subprocess.run(["/usr/bin/osascript", "-l", "JavaScript", "-e", _JXA, json.dumps(items, ensure_ascii=False)],
                          capture_output=True, text=True, env=UTF8, timeout=20)
    if proc.returncode != 0:
        raise TextInputError("pinyin_lookup_failed", "无法取得拼音：" + proc.stderr.strip()[:200])
    return json.loads(proc.stdout)


def _plain(syllable):
    syllable = unicodedata.normalize("NFD", syllable.lower()).replace("ü", "v")
    return "".join(ch for ch in syllable if "a" <= ch <= "z")


TABLE = None


def _table():
    """Per-character pinyin for every CJK Unified Ideograph, generated once and cached."""
    global TABLE
    if TABLE is not None:
        return TABLE
    path = RUN / "pinyin-table.json"
    try:
        TABLE = json.loads(path.read_text())
        return TABLE
    except Exception:
        pass
    chars = [chr(c) for c in range(0x4E00, 0xA000)]
    readings = _latin(chars)
    TABLE = {ch: _plain(r) for ch, r in zip(chars, readings) if _plain(r)}
    path.write_text(json.dumps(TABLE, ensure_ascii=False))
    return TABLE


def pinyin_fast(run):
    table = _table()
    out = [table.get(ch) for ch in run]
    if not all(out):
        return pinyin_of(run)
    return out


def pinyin_of(run):
    """One syllable per character; phrase-level reading first (handles 银行 → yin hang)."""
    whole, *singles = _latin([run] + list(run))
    syllables = [_plain(s) for s in whole.split()]
    if len(syllables) != len(run) or not all(syllables):
        syllables = [_plain(s) for s in singles]
    for ch, syl in zip(run, syllables):
        if not syl:
            raise TextInputError("no_pinyin", f"「{ch}」没有可用的拼音，请改用剪贴板方式。")
    return syllables


def join_pinyin(syllables):
    out = ""
    for syl in syllables:
        if out and syl[0] in "aoe":
            out += "'"
        out += syl
    return out


# ---------------------------------------------------------------- session
class Session:
    def __init__(self, request):
        self.request = request
        self.mode = None          # "pinyin" | "english" | None
        self.steps = []
        self._size = None
        self.profile = None
        self.ime = {}
        self.generation = self.input_generation = 0

    def observe(self, frame):
        width, height = frame.get("width"), frame.get("height")
        if type(width) is not int or type(height) is not int or min(width, height) <= 0:
            raise TextInputError("capture_unavailable", "当前有线画面没有可用的原生尺寸。")
        if self.profile and self.profile["sourceTag"] != frame.get("sourceTag"):
            raise TextInputError("text_source_changed", "文字核对时画面来源改变，请核对目标设备后重试。")
        rotated = self.profile is not None and self._size != (width, height)
        self._size = width, height
        if rotated:
            self.generation += 1
            self.ime.clear()
            self.load_profile()
        return rotated

    def dimensions(self):
        if self._size is None:
            self.observe(self.request("screenshot", {"scale": SHOT_SCALE, "format": "jpeg"}))
        return self._size

    @property
    def width(self):
        return self.dimensions()[0]

    @property
    def height(self):
        return self.dimensions()[1]

    def load_profile(self):
        profile = self.request("text_geometry", {})
        old = self.profile
        if old and (profile.get("deviceID") != old["deviceID"] or profile.get("sourceTag") != old["sourceTag"]):
            raise TextInputError("text_source_changed", "搜索框档案与当前画面来自不同设备。")
        self.profile = None
        self.observe(profile)
        w, h = self._size
        box = profile.get("spotlightField")
        if (not profile.get("deviceID") or not profile.get("sourceTag")
                or not isinstance(box, list) or len(box) != 4 or any(type(v) is not int for v in box)
                or not (0 <= box[0] < box[2] <= w and 0 <= box[1] < box[3] <= h)):
            raise TextInputError("calibration_required", "当前设备及方向没有有效的搜索框标定，请运行 deviceuse calibrate。")
        self.profile = profile

    def check_frame(self):
        if self.profile:
            return self.observe(self.request("screenshot", {"scale": SHOT_SCALE, "format": "jpeg"}))
        return False

    def allow_current_focus(self):
        # Only call after identifying the expected UI in the newly measured orientation.
        self.input_generation = self.generation

    def check_write(self):
        self.check_frame()
        if self.input_generation != self.generation:
            raise TextInputError("text_focus_changed", "已重新读取旋转后的画面，原输入位置仍需核对。")

    def key(self, key):
        self.check_write()
        self.request("key", {"key": key, "screenshot": False})

    def type_ascii(self, text):
        self.check_write()
        self.request("type", {"text": text, "screenshot": False})

    def settle(self, low=120, high=900):
        return self.request("wait_until_stable", {"minMs": low, "maxMs": high})

    def ocr(self, region=None):
        if region and self.check_frame():
            # Crops computed for the previous orientation cannot be used on this frame.
            region = None
        result = self.request("ocr", {"region": region} if region else {})
        if self.observe(result) and region:
            result = self.request("ocr", {})
            self.observe(result)
        return result.get("ocr", [])

    # -- input source
    def detect_mode(self):
        """Probe with one letter: pinyin shows a numbered candidate row (cancel with Esc),
        English inserts the letter (remove with Backspace)."""
        self.type_ascii("a")
        self.settle(150, 900)
        if self.candidates():
            self.key("escape")
            self.mode = "pinyin"
        else:
            self.key("backspace")
            self.mode = "english"
        self.settle(80, 600)
        self.steps.append({"detectedMode": self.mode})
        return self.mode

    def toggle(self):
        self.key("ctrl+space")
        time.sleep(0.25)
        self.mode = "english" if self.mode == "pinyin" else "pinyin"

    def ensure(self, mode):
        if self.mode is None:
            self.detect_mode()
        if self.mode != mode:
            self.toggle()

    # -- candidates
    def candidates(self):
        items = [item for item in self.ocr() if item.get("y", 0) > 80]
        rows = []
        for item in items:
            hits = len(CAND.findall(item["text"]))
            if not hits:
                continue
            for row in rows:
                if abs(row["y"] - item["y"]) < 30:
                    row["hits"] += hits
                    break
            else:
                rows.append({"y": item["y"], "hits": hits})
        if not rows:
            return None
        y = max(rows, key=lambda r: r["hits"])["y"]
        band = self.ocr([0, max(0, int(y) - 45), self.width, min(self.height, int(y) + 45)])
        band.sort(key=lambda item: item.get("x", 0))
        if not band:
            return None
        found = {}
        for number, text in CAND.findall(" ".join(item["text"] for item in band)):
            found.setdefault(int(number), text)
        lead = re.match(r"\s*([^\s\d<>]+)", band[0]["text"])
        if 1 not in found and lead and 2 in found:
            found[1] = lead.group(1)
        # A real candidate row is numbered 1, 2, 3 ... (rejects text such as "27个备忘录").
        run = 0
        while run + 1 in found:
            run += 1
        return found if run >= 3 else None

    def compose(self, target, syllables):
        """Type pinyin for target and commit candidates until all of target is entered."""
        self.type_ascii(join_pinyin(syllables))
        self.settle()
        done, pages, tries = 0, 0, 0
        while done < len(target):
            tries += 1
            if tries > 40:
                raise TextInputError("pinyin_stuck", "候选选择次数过多。")
            found = self.candidates()
            if found is None:
                return done, "no_candidates"
            rest = target[done:]
            best = None
            for number, text in sorted(found.items()):
                if rest.startswith(text) and (best is None or len(text) > len(best[1])):
                    best = (number, text)
            first = found.get(1, "")
            # The highlighted first candidate often OCRs with a wrong glyph. Same length and close
            # to the target is enough when no other candidate covers more of it.
            if first and (best is None or len(best[1]) < len(first)) and len(first) <= len(rest):
                want = rest[:len(first)]
                close = difflib.SequenceMatcher(None, first, want).ratio()
                if close >= 0.7 and len(first) >= 2:
                    best = (1, want)
                    self.log.append([self.ms(), "first≈", first, want])
            if best:
                self.key(str(best[0]))
                done += len(best[1])
                pages = 0
                self.steps.append({"chose": best[1], "key": best[0]})
                self.settle()
                continue
            if pages < 6:
                self.key("=")
                pages += 1
                self.settle()
                continue
            self.key("escape")
            self.settle()
            return done, "not_found"
        return done, "ok"

    def type_cjk(self, run):
        syllables = pinyin_of(run)
        self.ensure("pinyin")
        pos, retried = 0, False
        while pos < len(run):
            size = min(6, len(run) - pos)
            done, status = self.compose(run[pos:pos + size], syllables[pos:pos + size])
            if status == "no_candidates" and done == 0 and not retried:
                retried = True
                # Letters went in raw: the source was English after all.
                for _ in join_pinyin(syllables[pos:pos + size]):
                    self.key("backspace")
                self.mode = "english"
                self.toggle()
                continue
            pos += done
            if status == "ok":
                continue
            if done == 0:
                # Retry the next character alone with more candidate pages.
                done, status = self.compose(run[pos], syllables[pos:pos + 1])
                if done == 0:
                    raise TextInputError("pinyin_not_found",
                                         f"拼音候选里找不到「{run[pos]}」({syllables[pos]})。已输入到："
                                         f"{run[:pos]!r}。可改用 method=clipboard。")
                pos += done

    def type_mixed(self, text):
        for kind, part in segments(text):
            if kind == "cjk":
                self.type_cjk(part)
            elif kind == "punct":
                self.ensure("pinyin")
                self.type_ascii("".join(PINYIN_PUNCT[ch] for ch in part))
            else:
                self.ensure("english")
                self.type_ascii(part)
        self.ensure("english")


def shuangpin_suitable(text, limit=24):
    """Han text with pinyin punctuation (and a little ASCII), short enough to type."""
    try:
        parts = segments(text)
    except TextInputError:
        return False
    han = sum(len(p) for k, p in parts if k == "cjk")
    has_punct = any(k == "punct" for k, _ in parts)
    return (han > 0 or has_punct) and han <= limit and "\n" not in text


def pinyin_suitable(text, limit=12):
    """Short text made only of Han characters, pinyin punctuation and a little ASCII."""
    try:
        parts = segments(text)
    except TextInputError:
        return False
    # Pure Han only: one character per syllable makes the inserted length certain, and no
    # punctuation key can race the IME commit (a "." right after Space is sometimes swallowed).
    return len(parts) == 1 and parts[0][0] == "cjk" and len(text) <= limit


def segments(text):
    out = []
    for ch in text:
        if CJK.match(ch):
            kind = "cjk"
        elif ch in PINYIN_PUNCT:
            kind = "punct"
        elif ch in ASCII_OK:
            kind = "ascii"
        else:
            raise TextInputError("unsupported_text", f"拼音方式无法输入「{ch}」，请改用 method=clipboard。")
        if out and out[-1][0] == kind:
            out[-1][1] += ch
        else:
            out.append([kind, ch])
    return [(k, v) for k, v in out]


# ---------------------------------------------------------------- clipboard
_DASHES = str.maketrans({"—": "一", "－": "一", "–": "一", "ー": "一", "―": "一"})


def _norm(text):
    # OCR cannot tell 一 from a dash: compare them as one character on both sides.
    return re.sub(r"\s+", "", unicodedata.normalize("NFKC", text)).translate(_DASHES)


SHOT_SCALE = 0.0625   # Small samples keep frame comparisons inexpensive.


def _png_rows(data):
    """Return (width, height, bytes per pixel, filtered scanlines) of an 8-bit PNG.
    Scanlines are compared still filtered: PNG filters are local, so differing
    bytes sit at (or right next to) the changed pixels."""
    import base64, struct, zlib
    raw = base64.b64decode(data)
    pos, idat, width = 8, [], 0
    while pos < len(raw):
        length, kind = struct.unpack(">I4s", raw[pos:pos + 8])
        body = raw[pos + 8:pos + 8 + length]
        if kind == b"IHDR":
            width, height, depth, color = struct.unpack(">IIBB", body[:10])
            bpp = {2: 3, 6: 4, 0: 1, 4: 2}[color]
        elif kind == b"IDAT":
            idat.append(body)
        pos += 12 + length
    flat = zlib.decompress(b"".join(idat))
    stride = width * bpp + 1
    return width, height, bpp, [flat[i * stride:(i + 1) * stride] for i in range(height)]


def _frame(session):
    shot = session.request("screenshot", {"scale": SHOT_SCALE, "format": "png"})
    session.observe(shot)
    return _png_rows(shot["data"])


NOISE = 40   # byte delta below this is capture noise, not new content


def _diff_bands(a, b, limit=2):
    """Boxes (full-resolution pixels) of the most-changed horizontal bands between two frames,
    largest first. Scattered small changes (caret blink, a list preview) rank below the pasted line."""
    width, height, bpp, rows_a = a
    if a[:3] != b[:3]:
        raise TextInputError("text_geometry_changed", "核对前后画面时原生几何发生变化。")
    _, _, _, rows_b = b
    rows = []
    for y, (ra, rb) in enumerate(zip(rows_a, rows_b)):
        if ra == rb:
            continue
        xs = [i for i in range(1, len(ra)) if NOISE < (ra[i] - rb[i]) % 256 < 256 - NOISE]
        if xs:
            rows.append((y, len(xs), (xs[0] - 1) // bpp, (xs[-1] - 1) // bpp))
    bands = []
    for y, count, lo, hi in rows:
        if bands and y - bands[-1]["bottom"] <= 2:
            band = bands[-1]
            band["bottom"], band["score"] = y, band["score"] + count
            band["left"], band["right"] = min(band["left"], lo), max(band["right"], hi)
        else:
            bands.append({"top": y, "bottom": y, "left": lo, "right": hi, "score": count})
    bands.sort(key=lambda band: -band["score"])
    k = 1 / SHOT_SCALE
    return [[int(b["left"] * k), int(b["top"] * k), int((b["right"] + 1) * k), int((b["bottom"] + 1) * k), b["score"]]
            for b in bands[:limit]]


SAVED_DIR = RUN / "clipboard-user"         # every item/type of the user's own clipboard, kept until restored
OURS = RUN / "clipboard-ours.bin"          # text we last put on the clipboard
TOKEN = RUN / "clipboard-token"
CLIP_JS = CLIENT / "clipboard.js"


def _clip(*args, timeout=10):
    proc = subprocess.run(["/usr/bin/osascript", "-l", "JavaScript", str(CLIP_JS), *map(str, args)],
                          capture_output=True, text=True, env=UTF8, timeout=timeout)
    if proc.returncode != 0:
        raise TextInputError("clipboard_helper", "剪贴板辅助脚本失败：" + proc.stderr.strip()[:200])
    return proc.stdout.strip()


def _clipboard_is_ours():
    state = _state()
    if state.get("oursKind") == "image":
        return state.get("oursCount") is not None and _clip("count") == str(state.get("oursCount"))
    current = subprocess.run(["/usr/bin/pbpaste"], capture_output=True, env=UTF8).stdout
    return OURS.exists() and current == OURS.read_bytes() and current != b""


def _remember_user_clipboard():
    """Save the user's clipboard (all items and types, images included) unless it is already ours."""
    if SAVED_DIR.exists() and _clipboard_is_ours():
        return
    import shutil
    shutil.rmtree(SAVED_DIR, ignore_errors=True)
    SAVED_DIR.mkdir(mode=0o700, parents=True, exist_ok=True)
    _clip("save", SAVED_DIR)


def _set_text(text):
    _remember_user_clipboard()
    fd = os.open(OURS, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "wb") as handle:
        handle.write(text.encode())
    subprocess.run(["/usr/bin/pbcopy"], input=text.encode(), env=UTF8, check=True)
    _save_state(oursKind="text", oursCount=None)


def _set_image(path):
    _remember_user_clipboard()
    count = _clip("image", path)
    OURS.unlink(missing_ok=True)
    _save_state(oursKind="image", oursCount=int(count))


def _schedule_restore(after_s):
    """Put the user's clipboard back once input has paused, if nobody copied anything since.
    Restoring right away would make two clipboard changes in a row, which slows Universal Clipboard."""
    token = str(time.monotonic_ns())
    TOKEN.write_text(token)
    state = _state()
    check = ('/usr/bin/pbpaste | cmp -s - "$4"' if state.get("oursKind") == "text" else
             '[ "$(/usr/bin/osascript -l JavaScript "$5" count)" = "$6" ]')
    script = ('sleep "$1"; [ "$(cat "$2" 2>/dev/null)" = "$3" ] || exit 0; ' + check + ' || exit 0; '
              '/usr/bin/osascript -l JavaScript "$5" restore "$7" >/dev/null && rm -rf "$7" "$4"')
    subprocess.Popen(["/bin/sh", "-c", script, "restore", str(after_s), str(TOKEN), token, str(OURS),
                      str(CLIP_JS), str(state.get("oursCount")), str(SAVED_DIR)],
                     env=UTF8, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                     start_new_session=True)


def _strip_icon(seen):
    """Vision sometimes reads the search magnifier as Q, O or 9."""
    return [seen, seen[1:]] if seen[:1] in {"Q", "O", "9", "🔎", "🔍"} else [seen]


def _query_text(text):
    return unicodedata.normalize("NFKC", text).strip()


def _field_matches(seen, want):
    value = _query_text(seen)
    return any(read.lstrip() == want for read in _strip_icon(value)
               + (_strip_icon(value[:-1]) if value.endswith(("|", "丨")) else []))


def _search_placeholder(t):
    return any(v.casefold() in {"search", "搜索", "搜尋", "搜寻", "搜素"} for v in _strip_icon(_norm(t)))


def _search_heading(t):
    return _norm(t).casefold() in {"tophit", "sirisuggestions", "suggestions",
                                    "最佳搜索结果", "最佳匹配", "最佳搜尋結果", "siri建议", "siri建議"}


def _field_words(session, rows):
    x1, y1, x2, y2 = session.profile["spotlightField"]
    return [r for r in rows if x1 <= r["x"] + r["width"] / 2 <= x2
            and y1 <= r["y"] + r["height"] / 2 <= y2]


def _restored(session, before, after):
    # Require distinct text anchors to return to their original locations, across the screen.
    w, h = session.dimensions()
    def anchors(rows):
        result = {}
        for r in rows:
            t = _norm(r["text"])
            cy = r["y"] + r["height"] / 2
            if len(t) >= 2 and h * .07 < cy < h * .96 and not (_search_heading(t) or _search_placeholder(t)):
                result.setdefault(t, []).append((r["x"], cy))
        return result
    old, new = anchors(before), anchors(after)
    matches = [v[0] for t, v in old.items() if len(v) == len(new.get(t, [])) == 1
               and abs(v[0][0] - new[t][0][0]) < .018*w and abs(v[0][1] - new[t][0][1]) < .018*h]
    return len(matches) >= 2 and (max(y for _,y in matches)-min(y for _,y in matches) > h*.08
                                 or max(x for x,_ in matches)-min(x for x,_ in matches) > w*.12)


def confirm_on_ipad(session, text, tuning=None):
    """Read back a paste only in a positively identified, calibrated Spotlight query.
    If the caller is already typing into Spotlight, that single paste is the final action.
    Otherwise restore and verify the original foreground before the destination paste."""
    tuning = tuning or {}
    want = _query_text(text)
    empty_words = []
    query_anchor = None
    before = session.ocr()

    def anchor_for(rows):
        labels = [r for r in _field_words(session, rows) if _search_placeholder(r["text"])]
        return labels[0] if len(labels) == 1 else None

    def observe():
        rows = session.ocr()
        field = _field_words(session, rows)
        heading = any(_search_heading(r["text"]) for r in rows)
        if query_anchor is not None and not heading:
            # Compact Spotlight overlays Safari's tab strip. The profile spans the query's full
            # potential width; only the line beginning near its measured placeholder is editable.
            ax, ay, ah = query_anchor["x"], query_anchor["y"], query_anchor["height"]
            field = [r for r in field if abs(r["x"]-ax) <= max(2*ah, session.width*.035)
                     and abs((r["y"]+r["height"]/2) - (ay+ah/2)) <= max(ah,r["height"])*.65]
        return (rows, [_query_text(r["text"]) for r in field], heading)

    def placeholder(words):
        return any(_search_placeholder(t) for t in words)

    def wait(predicate, seconds):
        end = time.monotonic() + seconds
        while True:
            frame = observe()
            if predicate(*frame):
                return frame
            if time.monotonic() >= end:
                return None
            time.sleep(.06)

    def is_empty(rows, words, heading):
        return placeholder(words)

    def read_target(words):
        # The calibrated band may include neighboring OCR labels. A new query must replace the
        # placeholder and add a matching value which was absent from this band's earlier view.
        return (not placeholder(words) and sum(_field_matches(t, want) for t in words)
                > sum(_field_matches(t, want) for t in empty_words))

    first = [_query_text(r["text"]) for r in _field_words(session, before)]
    first_heading = any(_search_heading(r["text"]) for r in before)
    direct = placeholder(first)
    if first_heading and not direct:
        return False, {"error": "spotlight_query_not_empty", "attempts": 0}
    if direct and not first_heading:
        # Compact iPad Spotlight can show just a search box above the previous application.
        # Verify that this box really belongs to the shortcut-controlled overlay.
        query_anchor = anchor_for(before)
        if query_anchor is None:
            return False, {"error":"spotlight_focus_unconfirmed", "stage":"ambiguous_placeholder", "attempts":0}
        def base_page(rows, words, heading, reference):
            return not heading and not placeholder(words) and _restored(session, reference, rows)

        def stable_frame():
            settled = session.settle(450, 1500)
            return observe() if settled.get("stable") is True else None

        session.key("escape")
        closed = wait(lambda r,w,hd: base_page(r,w,hd,before), 2)
        if not closed:
            return False, {"error":"spotlight_focus_unconfirmed", "stage":"close_empty_with_escape", "attempts":0}
        base = stable_frame()
        if not base or not base_page(*base, closed[0]) or not base_page(*base, before):
            return False, {"error":"spotlight_focus_unconfirmed", "stage":"closed_page_not_stable", "attempts":0}
        for opening in (1, 2):
            session.key("cmd+space")
            fresh = stable_frame()
            if fresh and is_empty(*fresh):
                break
            appeared = wait(is_empty, 2.4)
            if appeared:
                fresh = stable_frame()
                if fresh and is_empty(*fresh):
                    break
            # A late animation or a missed shortcut can leave Safari still visible. A second
            # opening shortcut is safe only on a settled frame which still identifies that page.
            remaining = stable_frame()
            if opening == 2 or not remaining or not base_page(*remaining, base[0]):
                return False, {"error":"spotlight_focus_unconfirmed", "stage":"reopen_with_shortcut",
                               "openAttempts":opening, "attempts":0}
    elif not direct:
        session.key("cmd+space")
        opened = wait(lambda rows, words, heading: placeholder(words) or heading, 1.8)
        if not opened:
            _, words, heading = observe()
            if first and not heading and words != first:
                # The shortcut may have hidden a populated compact search box. Restore it intact.
                session.key("cmd+space")
            return False, {"error": "spotlight_not_open", "attempts": 0}
        if not placeholder(opened[1]):
            # iPadOS reopens Spotlight with the previous search still in the field, selected
            # (open_app leaves its own query there). This call opened the overlay itself and its
            # result heading is on screen, so the text is a remembered search and never part of
            # a document. Clear it; if the field does not become empty, close and report as before.
            cleared = None
            if opened[2] and tuning.get("clearRememberedQuery", True):
                session.allow_current_focus()
                session.key("backspace")
                cleared = wait(is_empty, 1.0)
                if not cleared:
                    _, _, still_open = observe()
                    if still_open:
                        session.key("cmd+a")
                        session.key("backspace")
                        cleared = wait(is_empty, 1.0)
            if not cleared:
                session.key("cmd+space")
                closed = wait(lambda r, w, hd: not hd and _restored(session, before, r), 1.4)
                return False, {"error": "spotlight_query_not_empty", "closed": bool(closed), "attempts": 0}

    session.foreground = before
    empty = wait(is_empty, .8)
    if not empty:
        return False, {"error": "spotlight_focus_unconfirmed", "attempts": 0}
    empty_rows, empty_words, titled = empty
    if query_anchor is None and not titled:
        query_anchor = anchor_for(empty_rows)
        if query_anchor is None:
            return False, {"error":"spotlight_focus_unconfirmed", "stage":"locate_compact_field", "attempts":0}
    session.allow_current_focus()
    try:
        session.key("cmd+v")
    except TextInputError as error:
        if error.code != "text_focus_changed" or not wait(is_empty, .8):
            raise
        session.allow_current_focus()
        session.key("cmd+v")
    timeout = tuning.get("confirmMaxMs", 6000) / 1000
    matched = wait(lambda rows, words, heading: read_target(words), timeout)
    details = {"attempts": 1, "destinationIsSpotlight": direct, "verified": bool(matched)}
    if direct and matched:
        return True, details
    rows, words, heading = observe()
    def overlay_present(rows, words, heading):
        if heading or placeholder(words) or read_target(words):
            return True
        # A stale paste can replace just the compact placeholder; identify its prior line and
        # unchanged surroundings before sending Escape, even when no suggestions are displayed.
        labels = [r for r in _field_words(session, empty_rows) if _search_placeholder(r["text"])]
        return bool(words and _restored(session, empty_rows, rows) and any(
            abs(r["x"]-p["x"]) < session.width * .05 and abs(r["y"]-p["y"]) < p["height"]
            for r in _field_words(session, rows) for p in labels))
    if not overlay_present(rows, words, heading):
        details["error"] = "spotlight_focus_unconfirmed"
        return False, details
    # Clear only our own scratch composition. Never send Esc or a delete after the sheet closed.
    if direct:
        if not placeholder(words):
            session.allow_current_focus()
            session.key("escape")
            if not wait(is_empty, 1):
                details["error"] = "spotlight_cleanup_unconfirmed"
        return False, details
    for _ in range(3):
        if _restored(session, before, rows) and not words and not heading:
            details["closed"] = True
            return bool(matched), details
        if not overlay_present(rows, words, heading):
            break
        session.allow_current_focus()
        session.key("escape")
        latest = wait(lambda r, w, hd: (_restored(session, before, r) and not hd
                            and not placeholder(w) and not read_target(w)) or placeholder(w), 1.2)
        rows, words, heading = latest or observe()
        if _restored(session, before, rows) and not heading and not placeholder(words) and not read_target(words):
            details["closed"] = True
            return bool(matched), details
    details["error"] = "spotlight_not_closed"
    return False, details


def paste_confirmed(session, text, tuning=None):
    """Clipboard paste that can never insert stale text: confirm in Spotlight first, then paste."""
    tuning = tuning or {}
    state = _state()
    if tuning.get("declareActive", True) and state.get("activeUntil", 0) < time.time() + 60:
        keep = tuning.get("keepActiveS", 300)
        subprocess.Popen(["/usr/bin/caffeinate", "-u", "-t", str(keep)], stdout=subprocess.DEVNULL,
                         stderr=subprocess.DEVNULL, start_new_session=True)
        _save_state(activeUntil=time.time() + keep)
    _set_text(text)
    try:
        ok, info = confirm_on_ipad(session, text, tuning)
        if not ok:
            return False, {"confirm": info, "pasted": False}
        if info.get("destinationIsSpotlight"):
            _remember_paste(session, text)
            return True, {"confirm": info, "pasted": True}
        original = session.ocr()
        if not _restored(session, session.foreground, original):
            raise TextInputError("text_focus_changed", "原输入界面已改变，无法确认粘贴目标。")
        session.allow_current_focus()
        before = _frame(session)
        session.key("cmd+v")
        end = time.monotonic() + tuning.get("landWaitMs", 1400) / 1000
        landed = False
        want = _norm(text)
        while time.monotonic() < end and not landed:
            time.sleep(0.06)
            shot = _frame(session)
            if before[:3] == shot[:3] and not _diff_bands(before, shot, 3):
                continue
            rows = session.ocr()
            def occurrences(items):
                # Include wrapped text while excluding clocks and unrelated OCR changes.
                height = max(1, sorted((r["height"] for r in items))[len(items)//2] // 2) if items else 1
                lines = sorted(items, key=lambda item: (round(item["y"] / height), item["x"]))
                return _norm("".join(r["text"] for r in lines)).count(want)
            landed = bool(want and occurrences(rows) > occurrences(original))
        info["pasted"] = True
        info["landed"] = landed
        _remember_paste(session, text)
        if not landed:
            raise TextInputError("destination_paste_unverified", "已在聚焦核对剪贴板，目标画面未能确认收到粘贴，请检查后再继续。")
        return True, {"confirm": info, "pasted": True}
    finally:
        _schedule_restore(tuning.get("restoreAfterS", 4))


def paste(session, text, tuning=None):
    """Mac pasteboard -> Universal Clipboard -> Cmd-V on the iPad.
    Verified by watching tiny frames for the change, then OCR of only the changed box."""
    tuning = tuning or {}
    pre_ms = tuning.get("preDelayMs", 60)
    deadline_s = tuning.get("maxWaitMs", 3000) / 1000
    min_width = tuning.get("minChangeWidth", 48)
    t0 = time.monotonic()
    marks, extra = {}, {}

    def mark(name):
        marks[name] = round((time.monotonic() - t0) * 1000)

    probe = _norm(text)[-8:]
    state = _state()
    previous_text = _previous_paste(session, state)
    previous = _norm(previous_text)
    if tuning.get("declareActive", True) and state.get("activeUntil", 0) < time.time() + 60:
        # Handoff / Universal Clipboard only advertises while the Mac counts as in use.
        # Keep that assertion alive for a few minutes so each paste does not wait for a wake-up.
        keep = tuning.get("keepActiveS", 300)
        subprocess.Popen(["/usr/bin/caffeinate", "-u", "-t", str(keep)], stdout=subprocess.DEVNULL,
                         stderr=subprocess.DEVNULL, start_new_session=True)
        _save_state(activeUntil=time.time() + keep)
        mark("declared_active")
    _set_text(text)
    mark("pbcopy")
    before = _frame(session)
    mark("before_frame")
    remaining = pre_ms / 1000 - (time.monotonic() - t0)
    if remaining > 0:
        time.sleep(remaining)
    session.key("cmd+v")
    mark("cmd_v")
    ok, polls, ocrs, changed, seen, retries, just_repasted = False, 0, 0, False, "", 0, False
    try:
        end = time.monotonic() + deadline_s
        while time.monotonic() < end:
            frame = _frame(session)
            polls += 1
            # Connected regions, not row bands: a sidebar changing on the same rows (Notes' list
            # preview) stays a separate region instead of swallowing the pasted lines.
            bands = [b for b in _diff_boxes(before, frame) if b[2] - b[0] >= min_width][:6]
            if not bands:
                # No second Cmd-V on silence: a slow paste could then land twice.
                continue
            if not changed:
                changed = True
                mark("first_change")
            texts = []
            for b in bands:
                # Extend to the right edge: a tight crop makes Vision drop a trailing 。
                items = session.ocr([max(0, b[0] - 60), max(0, b[1] - 20), session.width,
                                     min(session.height, b[3] + 20)])
                items.sort(key=lambda it: (round(it.get("y", 0) / 25), it.get("x", 0)))
                texts.append(" ".join(it["text"] for it in items))
            ocrs += len(texts)
            order = sorted(range(len(bands)), key=lambda i: bands[i][1])
            combos = [texts[i] for i in order] + [texts[order[a]] + texts[order[b]]
                                                  for a in range(len(order)) for b in range(a + 1, len(order))]
            seen = " | ".join(t[-20:] for t in texts)
            extra.setdefault("trace", []).append([round((time.monotonic() - t0) * 1000), seen[-60:]])
            for combo in combos:
                # Pasted text may wrap: a band per line, so also try two lines joined.
                if probe in _norm(combo):
                    ok = True
                    break
            if not ok and previous and previous != _norm(text):
                doubled = previous + previous if len(previous) <= 20 else None
                if (doubled and any(_norm(t).endswith(doubled) for t in texts)
                        and retries < tuning.get("staleRetries", 2)):
                    retries += 1
                    # Remove exactly the stale paste (the previous text, now doubled at the caret).
                    # Never Cmd-Z: Notes groups earlier typing into the same undo step.
                    for _ in range(len(previous_text)):
                        session.key("backspace")
                    time.sleep(tuning.get("retryDelayMs", 150) / 1000)
                    before = _frame(session)
                    session.key("cmd+v")
                    mark(f"repaste{retries}")
                    just_repasted = True
            if ok:
                break
            # Keep the pre-paste baseline: a wrapped paste can draw its lines at different moments,
            # and every line must stay visible to the line-pair check.
            just_repasted = False
        mark("verified" if ok else "gave_up")
    finally:
        _schedule_restore(tuning.get("restoreAfterS", 4))
    if ok:
        _remember_paste(session, text)
    # Unverified: leave the screen as it is and report. No Cmd-Z (it can take earlier typing too).
    return ok, {"probe": probe, "seen": seen[-20:], "changed": changed, "polls": polls, "ocrs": ocrs,
                "preDelayMs": pre_ms, "retries": retries, "timeline": marks, **extra}


def _diff_boxes(a, b, min_px=3):
    """Connected changed regions between two small frames, as full-resolution boxes.
    Separates side-by-side changes (a list thumbnail next to the pasted image)."""
    width, height, bpp, rows_a = a
    if a[:3] != b[:3]:
        raise TextInputError("text_geometry_changed", "核对前后画面时原生几何发生变化。")
    _, _, _, rows_b = b
    grid = [[False] * width for _ in range(height)]
    for y, (ra, rb) in enumerate(zip(rows_a, rows_b)):
        if ra == rb:
            continue
        for i in range(1, len(ra)):
            if NOISE < (ra[i] - rb[i]) % 256 < 256 - NOISE:
                grid[y][(i - 1) // bpp] = True
    seen, boxes = [[False] * width for _ in range(height)], []
    for y in range(height):
        for x in range(width):
            if not grid[y][x] or seen[y][x]:
                continue
            stack, x0, y0, x1, y1, n = [(y, x)], x, y, x, y, 0
            seen[y][x] = True
            while stack:
                cy, cx = stack.pop()
                n += 1
                x0, x1, y0, y1 = min(x0, cx), max(x1, cx), min(y0, cy), max(y1, cy)
                for ny in range(cy - 2, cy + 3):          # bridge 1-pixel gaps (text strokes, edges)
                    for nx in range(cx - 2, cx + 3):
                        if 0 <= ny < height and 0 <= nx < width and grid[ny][nx] and not seen[ny][nx]:
                            seen[ny][nx] = True
                            stack.append((ny, nx))
            if n >= min_px:
                k = 1 / SHOT_SCALE
                boxes.append([int(x0 * k), int(y0 * k), int((x1 + 1) * k), int((y1 + 1) * k)])
    boxes.sort(key=lambda bx: -(bx[2] - bx[0]) * (bx[3] - bx[1]))
    return boxes


def _image_size(path):
    out = subprocess.run(["/usr/bin/sips", "-g", "pixelWidth", "-g", "pixelHeight", str(path)],
                         capture_output=True, text=True, timeout=10).stdout
    w = re.search(r"pixelWidth: (\d+)", out)
    h = re.search(r"pixelHeight: (\d+)", out)
    return (int(w.group(1)), int(h.group(1))) if w and h else None


def paste_image(session, path, tuning=None):
    """Mac image file -> Mac clipboard -> Universal Clipboard -> Cmd-V on the iPad.
    Verified by the change it makes: a new block, not text, shaped like the image."""
    tuning = tuning or {}
    path = Path(path).expanduser()
    if not path.is_file():
        raise TextInputError("image_missing", f"找不到图片文件：{path}")
    size = _image_size(path)
    if not size:
        raise TextInputError("image_unreadable", f"无法读取图片尺寸：{path}")
    t0 = time.monotonic()
    marks, info = {}, {"imageSize": size}

    def mark(name):
        marks[name] = round((time.monotonic() - t0) * 1000)

    state = _state()
    if tuning.get("declareActive", True) and state.get("activeUntil", 0) < time.time() + 60:
        keep = tuning.get("keepActiveS", 300)
        subprocess.Popen(["/usr/bin/caffeinate", "-u", "-t", str(keep)], stdout=subprocess.DEVNULL,
                         stderr=subprocess.DEVNULL, start_new_session=True)
        _save_state(activeUntil=time.time() + keep)
    rows = session.ocr()
    words = _field_words(session, rows)
    if any(_search_placeholder(r["text"]) for r in words) or (words and any(_search_heading(r["text"]) for r in rows)):
        raise TextInputError("image_target_unavailable", "当前显示聚焦搜索，请将光标移至允许粘贴图片的输入区。")
    _set_image(path)
    mark("clipboard")
    ok, changed = False, False
    aspect_img = size[0] / size[1]
    previous = _norm(_previous_paste(session, _state()))[-8:]
    try:
        time.sleep(max(0, tuning.get("imagePreDelayMs", 500) / 1000 - (time.monotonic() - t0)))
        fresh = session.ocr()
        if not _restored(session, rows, fresh):
            raise TextInputError("text_focus_unconfirmed", "无法在当前画面确认原图片粘贴位置。")
        session.allow_current_focus()
        before = _frame(session)
        session.key("cmd+v")
        mark("cmd_v")
        end = time.monotonic() + tuning.get("imageWaitMs", 4000) / 1000
        prev = None
        while time.monotonic() < end and not ok:
            frame = _frame(session)
            boxes = [b for b in _diff_boxes(before, frame)
                     if b[2] - b[0] >= session.width / 16 and b[3] - b[1] >= session.height / 20]
            if boxes:
                changed = True
            if boxes != prev:          # wait for two identical polls: the paste has settled
                prev = boxes
                continue
            for cand in boxes:
                aspect_box = (cand[2] - cand[0]) / max(1, cand[3] - cand[1])
                if not 0.7 < aspect_box / aspect_img < 1.4:
                    continue
                text = _norm("".join(it["text"] for it in session.ocr(cand)))
                if previous and previous in text:
                    continue
                if len(text) < tuning.get("maxTextChars", 12):
                    ok = True
                    info.update({"box": cand, "aspectImage": round(aspect_img, 2),
                                 "aspectBox": round(aspect_box, 2)})
                    break
        mark("verified" if ok else "gave_up")
    finally:
        _schedule_restore(tuning.get("restoreAfterS", 4))
    info.update({"timeline": marks, "changed": changed})
    if not ok:
        raise TextInputError("image_paste_unverified", "图片粘贴没有通过画面核对，请检查当前输入位置及内容。" + json.dumps(info, ensure_ascii=False))
    return info


# ---------------------------------------------------------------- entry point
def type_text(request, args):
    args = dict(args)
    text = args.pop("text")
    method = args.pop("method", "auto")
    submit = args.pop("submit", False)
    if is_ascii(text) and method == "auto":
        method = "keyboard"
    session = Session(request)
    started = time.monotonic()
    detail = {"method": method}
    if method != "keyboard":
        session.load_profile()
    used = method
    if method == "keyboard":
        if re.search(r"[A-Za-z.,!?:;]", text):
            # Guard: never let ASCII land in a Chinese input method (it would compose or turn into 。).
            guard = Chinese(session)
            if guard.bar_glyph(wait_ms=0):
                request("key", {"key": "ctrl+space", "screenshot": False})
                session.ime["imeMode"] = "english"
                detail["switchedToEnglish"] = True
                time.sleep(0.1)
        request("type", {"text": text, "screenshot": False})
    else:
        used = None
        if method in ("auto", "clipboard"):
            # Mac clipboard -> confirmed in Spotlight -> pasted. No IME, no stale text.
            ok, info = paste_confirmed(session, text, dict(_state().get("clipboardTuning") or {}))
            detail["clipboard"] = info
            if ok:
                used = "clipboard"
            elif (method == "clipboard" or not info.get("confirm", {}).get("attempts")
                  or not info.get("confirm", {}).get("closed") or info.get("confirm", {}).get("error")):
                # forced clipboard, or Spotlight itself misbehaved: stop, the field is untouched
                raise TextInputError("clipboard_not_synced",
                                     "当前设备未能在聚焦搜索框核实剪贴板内容，请查看当前画面。"
                                     + json.dumps(info, ensure_ascii=False)[:800])
            else:
                method = "pinyin"     # clipboard is stuck on old content: type it with pinyin instead
        if method == "pinyin":
            detail["chinese"] = ChineseExact(session, _state().get("pinyinTuning")).run(text)
            if detail["chinese"].get("verified") not in (True, "selection"):
                raise TextInputError("chinese_unverified", "拼音选字后整行核对不一致，请看画面。"
                                     + json.dumps(detail, ensure_ascii=False)[-1200:])
            used = "pinyin"
        detail["method"] = used
    if submit:
        if used == "pinyin":
            time.sleep(0.4)           # the IME is still switching back to English: Return would be eaten
        elif method != "keyboard":
            time.sleep(0.15)          # Notes may still be applying the paste; an early Return gets lost
        session.key("return")
    if used != "keyboard" or submit:
        # A confirmed clipboard/IME operation is one logical text event. Never replay input for an observer.
        try:
            request("preview_typed", {"length": len(text)})
        except (OSError, RuntimeError):
            pass
    detail["elapsedMs"] = round((time.monotonic() - started) * 1000)
    final = {key: args[key] for key in ("screenshot", "settle", "scale", "format", "region", "ocr") if key in args}
    shot_started = time.monotonic()
    if final.get("screenshot") is False and not final.get("ocr") and "settle" not in final:
        result = {}   # caller wants no picture: the paste was already verified on screen
    else:
        result = request("batch", {"actions": [{"op": "wait", "args": {"ms": 0}}], **final})
    detail["finalShotMs"] = round((time.monotonic() - shot_started) * 1000)
    detail["totalMs"] = round((time.monotonic() - started) * 1000)
    result.pop("results", None)
    result.pop("completed", None)
    result["performed"] = "type"
    result["textInput"] = detail
    return result


def run_batch(request, args):
    """Run a batch that contains non-ASCII type steps step by step on the client side."""
    args = dict(args)
    details = []
    for index, step in enumerate(args.pop("actions")):
        op, params = step.get("op"), dict(step.get("args", {}))
        try:
            if op == "type":
                value = type_text(request, {**params, "screenshot": False})
            elif op in ("paste_image", "open_app"):
                value = dispatch(request, op, {**params, "screenshot": False})
            else:
                value = request(op, {**params, "screenshot": False} if op in ACTION_OPS else params)
        except Exception as error:
            raise TextInputError(getattr(error, "code", "batch_failed"), f"已完成 {index} 项。第 {index + 1} 项失败。{error}")
        if value.get("screenChanged"):
            if value.get("performed") is not False:
                details.append({k: v for k, v in {**value, "op": op}.items() if k != "data"})
            view = value if value.get("data") else {**value, **request("screenshot", {})}
            return {**view, "results": details, "completed": len(details)}
        details.append({k: v for k, v in {**value, "op": op}.items() if k != "data"})
    result = request("batch", {"actions": [{"op": "wait", "args": {"ms": 0}}], **args})
    result["results"] = details
    result["completed"] = len(details)
    return result


TOP_HIT = {"最佳搜索结果", "最佳匹配", "最佳搜尋結果", "最佳配對", "tophit", "tophits"}


def open_app(request, args):
    """Open an app by its displayed name. The daemon first searches with an alias or a Latin
    transliteration typed on the hardware keyboard. A name that search cannot find (for example
    音乐, transliterated yinle rather than yinyue) is pasted into Spotlight as written instead.
    A failed attempt always clears and closes the Spotlight sheet it opened."""
    args = dict(args)
    name = args["name"]
    final = {key: args[key] for key in ("screenshot", "settle", "scale", "format", "region", "ocr") if key in args}
    try:
        return request("open_app", args)
    except Exception as error:
        code = getattr(error, "code", None)
        if code not in ("app_not_found", "app_name"):
            raise
        failure = error
    session = Session(request)
    try:
        session.load_profile()
    except TextInputError:
        raise failure      # no Spotlight calibration on this device: report the search result as is

    def field(rows):
        return [_query_text(r["text"]) for r in _field_words(session, rows)]

    def empty(rows):
        return any(_search_placeholder(t) for t in field(rows))

    def wait(predicate, seconds):
        end = time.monotonic() + seconds
        while True:
            rows = session.ocr()
            if predicate(rows):
                return rows
            if time.monotonic() >= end:
                return None
            time.sleep(.06)

    def close():
        # Esc first clears a query, then dismisses the sheet. Stop as soon as no field text remains.
        for _ in range(2):
            rows = session.ocr()
            if not field(rows):
                return
            session.allow_current_focus()
            session.key("escape")
            session.settle(150, 700)

    session.allow_current_focus()
    if code == "app_not_found":
        # The daemon confirmed Spotlight before typing, so its own query is what the field holds.
        session.key("cmd+a")
        session.key("backspace")
    else:
        session.key("cmd+space")
    if not wait(empty, 1.6):
        close()
        raise failure
    if is_ascii(name):
        close()          # nothing else to try: leave the screen as the caller had it
        raise failure
    ok, info = paste_confirmed(session, name, dict(_state().get("clipboardTuning") or {}))
    if not ok or not info.get("confirm", {}).get("destinationIsSpotlight"):
        close()
        raise TextInputError("app_not_found", f"聚焦未显示名称匹配的 App「{name}」，且未能把原名贴入搜索框。"
                             + json.dumps(info, ensure_ascii=False)[:400])
    want = _norm(name).casefold()
    height = session.height

    def result(rows):
        heads = [r for r in rows if _norm(r["text"]).casefold() in TOP_HIT]
        if not heads:
            return None
        head = min(heads, key=lambda r: r["y"])
        below = [r for r in rows if r["y"] >= head["y"] + head["height"]
                 and r["y"] - head["y"] < height / 3 and _norm(r["text"]).casefold() == want]
        return min(below, key=lambda r: r["y"]) if below else None

    found = None
    end = time.monotonic() + 3
    while found is None and time.monotonic() < end:
        session.settle(150, 800)
        found = result(session.ocr())
    if found is None:
        close()
        raise TextInputError("app_not_found", f"聚焦未显示名称匹配的 App「{name}」。")
    # Return opens the first hit, which can be another app whose name merely contains this one
    # (网易云音乐 ahead of 音乐). Click the entry whose label is exactly the requested name: its
    # icon sits directly above the label, and the small label itself does not take the click.
    session.check_write()
    request("click", {"x": int(found["x"] + found["width"] / 2), "y": max(0, int(found["y"] - 2 * found["height"])),
                      "screenshot": False})
    session.settle(300, 1200)
    if any(_norm(r["text"]).casefold() in TOP_HIT for r in session.ocr()):
        close()
        raise TextInputError("app_open_unconfirmed", "聚焦面板仍在，未能确认 App 已打开，已关闭搜索面板。")
    view = {} if final.get("screenshot") is False and not final.get("ocr") else \
        request("batch", {"actions": [{"op": "wait", "args": {"ms": 0}}], **final})
    view.pop("results", None)
    view.pop("completed", None)
    view.update(app=name, searchResult=found["text"], searchMethod="pasted_name")
    return view


def needs_client(op, args):
    if op == "type":
        return True   # ASCII too: the input-source guard runs before every type
    if op == "open_app":
        return True   # a failed search is cleaned up, and a non-ASCII name can be pasted as written
    if op == "batch":
        return any(isinstance(step, dict) and step.get("op") == "paste_image" for step in args.get("actions", [])) or any(isinstance(step, dict) and step.get("op") == "type" and isinstance(step.get("args"), dict)
                   and (not is_ascii(step["args"].get("text", "")) or "method" in step["args"])
                   for step in args.get("actions", []))
    return False


# The switcher's cards keep sliding into place after the gesture ends. With the default short
# settle a screenshot can show a layout that moves before the caller clicks a card.
SWITCHER_SETTLE = {"minMs": 700, "maxMs": 1400}


def with_switcher_settle(op, args):
    if op == "app_switcher" and "settle" not in args:
        return {**args, "settle": dict(SWITCHER_SETTLE)}
    if op == "batch" and isinstance(args.get("actions"), list):
        steps = [({**step, "args": {**step["args"], "settle": dict(SWITCHER_SETTLE)}}
                  if isinstance(step, dict) and step.get("op") == "app_switcher"
                  and isinstance(step.get("args"), dict) and "settle" not in step["args"] else step)
                 for step in args["actions"]]
        return {**args, "actions": steps}
    return args


def dispatch(request, op, args):
    args = with_switcher_settle(op, args)
    if op == "paste_image":
        args = dict(args)
        session = Session(request)
        session.load_profile()
        detail = paste_image(session, args.pop("path"), _state().get("clipboardTuning"))
        final = {key: args[key] for key in ("screenshot", "settle", "scale", "format", "region", "ocr") if key in args}
        result = {} if final.get("screenshot") is False and not final.get("ocr") else \
            request("batch", {"actions": [{"op": "wait", "args": {"ms": 0}}], **final})
        result["performed"] = "paste_image"
        result["image"] = detail
        return result
    if not needs_client(op, args):
        if op == "type":
            args = {k: v for k, v in args.items() if k != "method"}
        return request(op, args)
    if op == "open_app":
        return open_app(request, args)
    return type_text(request, args) if op == "type" else run_batch(request, args)


# ---------------------------------------------------------------- fast pinyin (diff-driven)
CIRCLED = {ord(c): str(i + 1) + " " for i, c in enumerate("①②③④⑤⑥⑦⑧⑨")}


def parse_candidate_rows(items):
    """Candidate dict from OCR items of a small region, or None. Items are grouped into rows;
    a real candidate row is numbered 1, 2, 3 ... in order."""
    rows = []
    for item in sorted(items, key=lambda it: (it.get("y", 0), it.get("x", 0))):
        for row in rows:
            if abs(row[0] - item.get("y", 0)) < 25:
                row[1].append(item)
                break
        else:
            rows.append([item.get("y", 0), [item]])
    for _, row in rows:
        row.sort(key=lambda it: it.get("x", 0))
        # The highlighted first number often OCRs as a circled digit (①).
        joined = " ".join(it["text"] for it in row).translate(CIRCLED)
        found = {}
        for number, text in CAND.findall(joined):
            found.setdefault(int(number), text)
        lead = re.match(r"\s*([^\s\d<>]+)", row[0]["text"])
        if 1 not in found and lead and 2 in found:
            found[1] = lead.group(1)
        run = 0
        while run + 1 in found:
            run += 1
        # Numbered 1, 2, 3 ... — or at least four numbered entries (a first candidate such as
        # "一" can be lost by OCR).
        if run >= 3 or len(found) >= 4:
            return found
    return None


class FastPinyin:
    def __init__(self, session, tuning=None):
        self.s = session
        self.t = tuning or {}
        self.mode = self.s.ime.get("imeMode", "english")
        self.log = []
        self.t0 = time.monotonic()

    def ms(self):
        return round((time.monotonic() - self.t0) * 1000)

    def switch(self, mode, settle=True):
        if self.mode != mode:
            self.s.key("ctrl+space")
            self.mode = mode
            if settle:
                time.sleep(self.t.get("switchMs", 50) / 1000)
            self.log.append([self.ms(), "switch", mode])

    def wait_quiet(self, base):
        """Wait until two consecutive small frames match (the IME has caught up with the keys)."""
        end = time.monotonic() + self.t.get("quietMaxMs", 1200) / 1000
        prev = _frame(self.s)
        while time.monotonic() < end:
            frame = _frame(self.s)
            if not [b for b in _diff_bands(prev, frame, limit=1) if b[2] - b[0] >= 48]:
                self.log.append([self.ms(), "quiet"])
                return frame
            prev = frame
        return prev

    @staticmethod
    def complete(items, expect):
        """True when the composing pinyin on screen matches all the letters typed, so the
        candidate row is for the whole input and not for a prefix the IME is still processing."""
        if not expect:
            return True
        seen = re.sub(r"[^a-z]", "", " ".join(it["text"] for it in items).lower())
        if expect in seen:
            return True
        tail = seen[-len(expect) - 4:]
        return difflib.SequenceMatcher(None, tail, expect).ratio() >= 0.85 and len(tail) >= len(expect) - 1

    def read(self, base, deadline_ms=None, stale=None, expect=""):
        """Read the numbered candidate row: first from the remembered bar position, else by
        polling small frames for a changed band that OCRs as a candidate row."""
        end = time.monotonic() + (deadline_ms or self.t.get("candidateWaitMs", 900)) / 1000
        seen_text = ""
        bar = self.s.ime.get("candidateBar")
        if bar:
            for _ in range(self.t.get("barReads", 6)):
                items = self.s.ocr(bar)
                found = parse_candidate_rows(items)
                self.log.append([self.ms(), "bar", " ".join(it["text"] for it in items)[:40]])
                if found and found != stale and self.complete(items, expect):
                    return found, None, " ".join(it["text"] for it in items)
                time.sleep(0.03)
        while time.monotonic() < end:
            frame = _frame(self.s)
            for box in _diff_bands(base, frame, limit=3):
                if box[2] - box[0] < 48:
                    continue
                region = [max(0, box[0] - 16), max(0, box[1] - 16),
                          min(self.s.width, box[2] + 16), min(self.s.height, box[3] + 16)]
                items = self.s.ocr(region)
                seen_text = " ".join(it["text"] for it in items)
                found = parse_candidate_rows(items)
                self.log.append([self.ms(), "ocr", region, seen_text[:40]])
                if found and found != stale and self.complete(items, expect):
                    rows = [it for it in items if CAND.search(it["text"])]
                    ys = [it.get("y", 0) for it in rows] or [region[1]]
                    hs = [it.get("height", 40) for it in rows] or [40]
                    # Keep the composing line above the row in view: it shows the pinyin typed so far.
                    top = max(0, min(ys) - self.t.get("composeAbove", 130))
                    self.s.ime.update(candidateBar=[0, top, self.s.width, min(self.s.height, max(ys) + max(hs) + 20)])
                    return found, frame, seen_text
        return None, None, seen_text

    def compose(self, target, syllables, recovered=False):
        letters = join_pinyin(syllables)
        base = _frame(self.s)
        self.s.type_ascii(letters)
        self.log.append([self.ms(), "typed", letters])
        done, pages, last = 0, 0, None
        while done < len(target):
            self.wait_quiet(base)
            expect = join_pinyin(syllables[done:]).replace("'", "")
            found, frame, seen = self.read(base, stale=last, expect=expect)
            last = found
            if not found:
                plain = re.sub(r"[^a-z]", "", seen.lower())
                if done == 0 and not recovered and letters.replace("'", "")[:4] in plain:
                    # Letters went in raw: the input source was English. Remove them and retry.
                    for _ in letters:
                        self.s.key("backspace")
                    self.mode = "english"
                    self.switch("pinyin")
                    return self.compose(target, syllables, recovered=True)
                raise TextInputError("pinyin_no_candidates", f"没有读到候选栏（{target}）。画面文字：{seen[:60]}")
            rest = target[done:]
            best = None
            for number, text in sorted(found.items()):
                if rest.startswith(text) and (best is None or len(text) > len(best[1])):
                    best = (number, text)
            first = found.get(1, "")
            # The highlighted first candidate often OCRs with a wrong glyph. Same length and close
            # to the target is enough when no other candidate covers more of it.
            if first and (best is None or len(best[1]) < len(first)) and len(first) <= len(rest):
                want = rest[:len(first)]
                close = difflib.SequenceMatcher(None, first, want).ratio()
                if close >= 0.7 and len(first) >= 2:
                    best = (1, want)
                    self.log.append([self.ms(), "first≈", first, want])
            if best:
                self.s.key(str(best[0]))
                done += len(best[1])
                pages = 0
                self.log.append([self.ms(), "chose", best[1], best[0]])
                base = frame or _frame(self.s)
                continue
            if pages < self.t.get("maxPages", 4):
                self.s.key("=")
                pages += 1
                base = frame or _frame(self.s)
                continue
            self.s.key("escape")
            raise TextInputError("pinyin_not_found", f"候选里找不到「{rest[:4]}…」，已输入到「{target[:done]}」。")
        return done

    def run(self, text):
        try:
            for kind, part in segments(text):
                if kind == "cjk":
                    syllables = pinyin_fast(part)
                    self.switch("pinyin")
                    pos = 0
                    while pos < len(part):
                        size = min(self.t.get("chunk", 6), len(part) - pos)
                        self.compose(part[pos:pos + size], syllables[pos:pos + size])
                        pos += size
                elif kind == "punct":
                    self.switch("pinyin")
                    self.s.type_ascii("".join(PINYIN_PUNCT[ch] for ch in part))
                else:
                    self.switch("english")
                    self.s.type_ascii(part)
        except Exception as error:
            try:
                self.s.key("escape")
            except Exception:
                pass
            raise TextInputError(getattr(error, "code", "pinyin_failed"),
                                 f"{error} 时间线：{json.dumps(self.log, ensure_ascii=False)[-1500:]}") from error
        finally:
            try:
                self.switch("english", settle=False)
            finally:
                self.s.ime.update(imeMode=self.mode)
        return {"timeline": self.log, "elapsedMs": self.ms()}


# ---------------------------------------------------------------- pinyin by space-commit
DASH_AS_YI = str.maketrans({"—": "一", "－": "一", "–": "一", "ー": "一"})   # OCR reads 一 as a dash
TRAILING_NOISE = re.compile(r"(拼|双|A|\||｜|—|-)+$")


def _seen_text(session, bands):
    """OCR each changed band across the full screen width (a tight box makes Vision drop a
    trailing 。), then keep only the lines that overlap the change horizontally."""
    texts = []
    for box in bands:
        region = [0, max(0, box[1] - 20), session.width, min(session.height, box[3] + 20)]
        items = session.ocr(region)
        keep = []
        for it in items:
            x0 = it.get("x", 0)
            x1 = x0 + it.get("width", 0)
            if x1 >= box[0] - 40 and x0 <= box[2] + 40:
                keep.append(it)
        keep.sort(key=lambda it: (round(it.get("y", 0) / 25), it.get("x", 0)))
        texts.append(" ".join(it["text"] for it in keep))
    return texts


class SpacePinyin:
    """Type full pinyin and commit the first candidate with Space; one character per syllable,
    so a correct commit inserts exactly len(text) characters. Verified once at the end by OCR of
    the changed band only. A wrong commit is replaced by selecting those characters and pasting."""

    def __init__(self, session, tuning=None):
        self.s = session
        self.t = tuning or {}
        self.mode = self.s.ime.get("imeMode", "english")
        self.log = []
        self.t0 = time.monotonic()

    def ms(self):
        return round((time.monotonic() - self.t0) * 1000)

    def switch(self, mode):
        if self.mode != mode:
            self.s.key("ctrl+space")
            self.mode = mode
            self.log.append([self.ms(), "switch", mode])

    def quiet(self, prev):
        end = time.monotonic() + self.t.get("quietMaxMs", 1000) / 1000
        while time.monotonic() < end:
            frame = _frame(self.s)
            if not [b for b in _diff_bands(prev, frame, limit=1) if b[2] - b[0] >= 48]:
                return frame
            prev = frame
        return prev

    def check(self, base, want):
        """Poll until the text ends with `want` (success) or the screen has stayed the same for
        idleMs while not matching (the IME is done and the result is wrong). Never judge earlier:
        the iPad input method can lag the keys by a few hundred milliseconds."""
        end = time.monotonic() + self.t.get("checkMaxMs", 2500) / 1000
        idle_ms = self.t.get("idleMs", 300)
        last, same_since, texts = None, time.monotonic(), []
        while time.monotonic() < end:
            frame = _frame(self.s)
            bands = [b for b in _diff_bands(base, frame, limit=4) if b[2] - b[0] >= 48]
            texts = [t for t in _seen_text(self.s, bands) if _norm(t) not in ("", "拼", "A", "拼A")]
            for text in texts:
                if TRAILING_NOISE.sub("", _norm(text)).endswith(want):
                    self.log.append([self.ms(), "check", "ok"])
                    return True, texts
            key = tuple(_norm(t) for t in texts)
            if key != last:
                last, same_since = key, time.monotonic()
            elif (time.monotonic() - same_since) * 1000 >= idle_ms:
                break
        self.log.append([self.ms(), "check", [t[-30:] for t in texts]])
        return False, texts

    def detect(self):
        """Read the input-source glyph on the iPad's keyboard shortcut bar: 拼 or A."""
        h, w = self.s.height, self.s.width
        items = self.s.ocr([0, max(0, h - int(self.t.get("barStrip", max(1, h // 10)))), w, h])
        glyphs = [it["text"].strip() for it in items if it["text"].strip() in ("拼", "A")]
        if glyphs:
            self.mode = "pinyin" if glyphs[0] == "拼" else "english"
            self.log.append([self.ms(), "detected", self.mode])
        return self.mode

    def run(self, text):
        want = _norm(text)
        self.detect()
        base = _frame(self.s)
        self.log.append([self.ms(), "base"])
        for kind, part in segments(text):
            if kind == "cjk":
                syllables = pinyin_fast(part)
                self.switch("pinyin")
                pos = 0
                while pos < len(part):
                    size = min(self.t.get("chunk", 6), len(part) - pos)
                    self.s.type_ascii(join_pinyin(syllables[pos:pos + size]) + " ")
                    pos += size
            elif kind == "punct":
                self.switch("pinyin")
                self.s.type_ascii("".join(PINYIN_PUNCT[ch] for ch in part))
            else:
                self.switch("english")
                self.s.type_ascii(part)
        self.log.append([self.ms(), "typed"])
        ok, texts = self.check(base, want)
        extra_spaces = 0
        while not ok and self.mode == "pinyin" and extra_spaces < 3 and any(re.search(r"[a-z]{2}", t) for t in texts):
            # Part of the pinyin is still composing: commit the next first candidate.
            self.s.key("space")
            extra_spaces += 1
            ok, texts = self.check(base, want)
        self.switch("english")
        self.s.ime.update(imeMode=self.mode)
        result = {"timeline": self.log, "verified": ok}
        if not ok:
            tails = [TRAILING_NOISE.sub("", _norm(t)) for t in texts]
            n = len(text)
            safe = (pinyin_suitable(text) and any(len(t) >= n and all(CJK.match(c) for c in t[-n:]) for t in tails)
                    and not any(re.search(r"[a-z]", t[-n - 8:]) for t in tails))
            if not safe:
                raise TextInputError("pinyin_unverified", "拼音输入与目标不一致，且无法确定插入范围，未自动修改，请看画面。" +
                                     json.dumps(result, ensure_ascii=False)[:1500])
            # Exactly len(text) Han characters were committed (one per syllable): remove them and paste.
            for _ in range(n):
                self.s.key("backspace")
            self.log.append([self.ms(), "removed", n, tails[0][-n:] if tails else ""])
            fixed, info = paste(self.s, text, {**(_state().get("clipboardTuning") or {}), "preDelayMs": 300})
            result["replaced"] = {"ok": fixed, **{k: info[k] for k in ("timeline", "retries") if k in info}}
            if not fixed:
                raise TextInputError("pinyin_unverified", "拼音选错后已删除这几个字，但剪贴板补救没有通过核对。" +
                                     json.dumps(result, ensure_ascii=False)[:1500])
        result["elapsedMs"] = self.ms()
        return result


# ---------------------------------------------------------------- 小鹤双拼 (Xiaohe Shuangpin)
XH_INITIAL = {"zh": "v", "ch": "i", "sh": "u"}
XH_FINAL = {"iu": "q", "ei": "w", "e": "e", "uan": "r", "van": "r", "ue": "t", "ve": "t", "un": "y", "vn": "y",
            "u": "u", "i": "i", "uo": "o", "o": "o", "ie": "p", "a": "a", "ong": "s", "iong": "s", "ai": "d",
            "en": "f", "eng": "g", "ang": "h", "an": "j", "uai": "k", "ing": "k", "uang": "l", "iang": "l",
            "ou": "z", "ia": "x", "ua": "x", "ao": "c", "ui": "v", "v": "v", "in": "b", "iao": "n", "ian": "m"}
XH_ZERO = {"a": "aa", "o": "oo", "e": "ee", "ai": "ai", "ei": "ei", "ao": "ao", "ou": "ou", "an": "an",
           "en": "en", "er": "er", "ang": "ah", "eng": "eg"}


def xiaohe(syllable):
    """Two keys for one pinyin syllable (ü written as v), or None if the scheme has no code."""
    if syllable in XH_ZERO:
        return XH_ZERO[syllable]
    for initial in ("zh", "ch", "sh"):
        if syllable.startswith(initial):
            head, rest = XH_INITIAL[initial], syllable[2:]
            break
    else:
        head, rest = syllable[:1], syllable[1:]
        if head in "aeiouv":
            return None
    key = XH_FINAL.get(rest)
    return head + key if key else None


class Shuangpin(SpacePinyin):
    """Same flow as SpacePinyin with two keys per character, and short pauses where the iPad
    input method drops a Space or punctuation key that arrives while it is still busy."""

    GLYPHS = ("双", "拼", "A")

    def detect(self):
        h, w = self.s.height, self.s.width
        items = self.s.ocr([0, max(0, h - int(self.t.get("barStrip", max(1, h // 10)))), w, h])
        hits = [it for it in items if it["text"].strip() in self.GLYPHS]
        if hits:
            glyph = hits[0]["text"].strip()
            self.mode = "english" if glyph == "A" else "pinyin"
            self.glyph = glyph
            self.glyph_at = (hits[0].get("x", 0) + hits[0].get("width", 0) // 2,
                             hits[0].get("y", 0) + hits[0].get("height", 0) // 2)
            self.log.append([self.ms(), "detected", glyph])
        return self.mode

    def pick(self, label):
        """Choose an input source from the shortcut bar's glyph menu."""
        x, y = self.glyph_at
        self.s.request("click", {"x": x, "y": y, "screenshot": False})
        time.sleep(0.5)
        self.s.request("tap_text", {"text": label, "match": "exact", "screenshot": False, "timeoutMs": 1500})
        time.sleep(0.4)
        self.detect()
        self.log.append([self.ms(), "menu", label, self.glyph])

    def finish_english(self):
        """Leave the iPad on English. After a menu pick, pick English from the menu too, so that
        Ctrl-Space keeps toggling 双拼 <-> English next time."""
        if getattr(self, "used_menu", False):
            self.detect()
            self.pick("English (US)")
        else:
            self.s.key("ctrl+space")
            time.sleep(self.t.get("barUpdateMs", 250) / 1000)
            self.detect()
            if self.glyph != "A":
                self.pick("English (US)")
        self.mode = "english" if self.glyph == "A" else "pinyin"
        if self.glyph != "A":
            raise TextInputError("wrong_source", f"输入后没能切回英文（现在是 {self.glyph}）。")

    def ensure_shuangpin(self):
        """Ctrl-Space returns to the previously used source, which may be full Pinyin when
        several Chinese keyboards exist. Confirm the bar glyph and pick 简体双拼 from its menu."""
        if self.glyph == "双":
            return
        if self.glyph == "A":
            self.s.key("ctrl+space")
            time.sleep(self.t.get("barUpdateMs", 250) / 1000)
            self.detect()
            if self.glyph == "双":
                return
        if self.glyph in ("拼", "A") and getattr(self, "glyph_at", None):
            self.pick("简体双拼")
            self.used_menu = True
        if self.glyph != "双":
            raise TextInputError("wrong_source", f"没能切换到双拼输入法（现在是 {self.glyph}）。")
        self.log.append([self.ms(), "shuangpin_ready"])

    def run(self, text):
        want = _norm(text)
        self.glyph = None
        self.detect()
        start_english = self.glyph == "A"
        gap = self.t.get("gapMs", 70) / 1000
        plan = []
        for kind, part in segments(text):
            if kind == "cjk":
                codes = [xiaohe(s) for s in pinyin_fast(part)]
                if not all(codes):
                    raise TextInputError("no_shuangpin", f"「{part}」里有双拼编不出的音节。")
                plan.append((kind, part, codes))
            else:
                plan.append((kind, part, None))
        if any(kind != "ascii" for kind, _, _ in plan):
            self.ensure_shuangpin()
            self.mode = "pinyin"
        base = _frame(self.s)
        self.log.append([self.ms(), "base"])
        for kind, part, codes in plan:
            if kind == "cjk":
                if self.mode != "pinyin":
                    self.switch("pinyin")
                    time.sleep(gap)
                pos = 0
                while pos < len(part):
                    size = min(self.t.get("chunk", 6), len(part) - pos)
                    self.s.type_ascii("".join(codes[pos:pos + size]))
                    time.sleep(gap)            # let the IME finish candidates before Space
                    self.s.key("space")
                    time.sleep(gap)            # and finish the commit before the next key
                    pos += size
            elif kind == "punct":
                if self.mode != "pinyin":
                    self.switch("pinyin")
                    time.sleep(gap)
                self.s.type_ascii("".join(PINYIN_PUNCT[ch] for ch in part))
            else:
                self.switch("english")
                self.s.type_ascii(part)
        self.log.append([self.ms(), "typed"])
        ok, texts = self.check(base, want)
        if self.mode == "pinyin":
            self.finish_english()
        self.s.ime.update(imeMode=self.mode)
        result = {"timeline": self.log, "verified": ok, "scheme": "xiaohe"}
        if not ok:
            raise TextInputError("shuangpin_unverified", "双拼输入没有通过核对，未自动修改，请看画面。" +
                                 json.dumps(result, ensure_ascii=False)[:1500])
        result["elapsedMs"] = self.ms()
        return result


# ---------------------------------------------------------------- adaptive Chinese (whichever IME is active)
class Chinese(SpacePinyin):
    """Ctrl-Space only ever toggles English <-> the most recently used Chinese source, so the
    user's own choice is never changed. The bar glyph (拼 / 双, both read reliably by OCR) is
    read after the first codes are typed and before Space; a mismatch is cancelled with Esc and
    retyped in the other scheme. Nothing is committed until the scheme is confirmed."""

    SCHEMES = {"双": "xiaohe", "拼": "full"}

    def bar_glyph(self, wait_ms=None):
        """拼 or 双 from the shortcut bar, polling briefly: the bar redraws a little after Ctrl-Space."""
        end = time.monotonic() + (self.t.get("barWaitMs", 700) if wait_ms is None else wait_ms) / 1000
        h, w = self.s.height, self.s.width
        previous = None
        while True:
            items = self.s.ocr([0, max(0, h - int(self.t.get("barStrip", max(1, h // 10)))), w, h])
            glyph = next((it["text"].strip() for it in items if it["text"].strip() in ("双", "拼")), None)
            if wait_ms == 0:
                return glyph
            # Accept a glyph only when two reads ~80 ms apart agree: the bar may still be redrawing.
            if glyph and glyph == previous:
                return glyph
            previous = glyph
            if time.monotonic() >= end:
                return None
            time.sleep(self.t.get("barRereadMs", 80) / 1000)

    def caret_region(self, base):
        """The composing line and its candidate row: among the rows that changed when the first
        letters went in, the band whose OCR is a numbered candidate row (list previews and other
        incidental changes are skipped). Covers the text line(s) just above it."""
        end = time.monotonic() + self.t.get("caretWaitMs", 800) / 1000
        while time.monotonic() < end:
            frame = _frame(self.s)
            for box in _diff_bands(base, frame, limit=4):
                if box[2] - box[0] < 48:
                    continue
                band = [0, max(0, box[1] - 10), self.s.width, min(self.s.height, box[3] + 10)]
                items = self.s.ocr(band)
                rows = [it for it in items if CAND.search(it["text"].translate(CIRCLED))]
                if parse_candidate_rows(items) and rows:
                    top = min(it.get("y", 0) for it in rows)
                    region = [0, max(0, top - self.t.get("above", 170)), self.s.width,
                              min(self.s.height, top + self.t.get("below", 60))]
                    self.log.append([self.ms(), "caret", region])
                    return region
            time.sleep(0.03)
        self.log.append([self.ms(), "caret", None])
        return None

    def check_region(self, region, want):
        end = time.monotonic() + self.t.get("checkMaxMs", 2000) / 1000
        last, since, text = None, time.monotonic(), ""
        respaces = 0
        while time.monotonic() < end:
            items = self.s.ocr(region)
            items.sort(key=lambda it: (round(it.get("y", 0) / 25), it.get("x", 0)))
            text = " ".join(it["text"] for it in items)
            seen = TRAILING_NOISE.sub("", _norm(text))
            dashless = seen.translate(DASH_AS_YI)
            if seen.endswith(want) or (dashless.endswith(want) and not want.translate(DASH_AS_YI) != want):
                self.log.append([self.ms(), "check", "ok"])
                return True, [text]
            if (self.mode == "pinyin" and respaces < 2 and parse_candidate_rows(items)
                    and getattr(self, "pending_punct", "") == ""):
                # The candidate row is still up: the IME swallowed the Space. Commit again.
                respaces += 1
                self.s.key("space")
                self.log.append([self.ms(), "respace"])
                time.sleep(self.t.get("gapMs", 70) / 1000)
                if getattr(self, "tail_punct", ""):
                    self.s.type_ascii(self.tail_punct)
                    time.sleep(self.t.get("gapMs", 70) / 1000)
                last, since = None, time.monotonic()
                continue
            if seen != last:
                last, since = seen, time.monotonic()
            elif (time.monotonic() - since) * 1000 >= self.t.get("idleMs", 300):
                break
            time.sleep(0.03)
        self.log.append([self.ms(), "check", text[-40:]])
        return False, [text]

    @staticmethod
    def encode(syllables, scheme):
        if scheme == "xiaohe":
            codes = [xiaohe(s) for s in syllables]
            if not all(codes):
                return None
            return "".join(codes)
        return join_pinyin(syllables)

    def run(self, text):
        want = _norm(text)
        state = self.s.ime
        self.mode = state.get("imeMode", "english")
        scheme = self.SCHEMES.get(state.get("chineseGlyph", "双"), "xiaohe")
        gap = self.t.get("gapMs", 70) / 1000
        plan = []
        for kind, part in segments(text):
            plan.append((kind, part, pinyin_fast(part) if kind == "cjk" else None))
        base = _frame(self.s)
        confirmed, region = False, None
        for kind, part, syllables in plan:
            if kind == "ascii":
                self.switch("english")
                self.s.type_ascii(part)
                continue
            if self.mode != "pinyin":
                self.switch("pinyin")
            if kind == "punct":
                keys = "".join(PINYIN_PUNCT[ch] for ch in part)
                self.s.type_ascii(keys)
                self.tail_punct = keys
                time.sleep(gap)
                continue
            pos = 0
            while pos < len(part):
                size = min(self.t.get("chunk", 6), len(part) - pos)
                chunk = syllables[pos:pos + size]
                letters = self.encode(chunk, scheme) or self.encode(chunk, "full")
                self.s.type_ascii(letters)
                started = time.monotonic()
                if region is None:
                    region = self.caret_region(base)
                if not confirmed:
                    glyph = self.bar_glyph()
                    self.log.append([self.ms(), "glyph", glyph])
                    if glyph is None:
                        # No Chinese glyph: the source was English and the letters went in raw.
                        self.raw_retries = getattr(self, "raw_retries", 0) + 1
                        if self.raw_retries > 1:
                            raise TextInputError("no_chinese_source", "切换后底栏仍没有中文输入法图标，已停止。")
                        for _ in letters:
                            self.s.key("backspace")
                        self.mode = "english"
                        self.switch("pinyin")
                        time.sleep(gap)
                        continue
                    actual = self.SCHEMES[glyph]
                    self.s.ime.update(chineseGlyph=glyph)
                    if actual != scheme:
                        self.s.key("escape")          # cancel the composition: nothing committed
                        scheme = actual
                        time.sleep(gap)
                        confirmed = True
                        continue
                    confirmed = True
                left = gap - (time.monotonic() - started)
                if left > 0:
                    time.sleep(left)
                self.s.key("space")
                self.tail_punct = ""
                time.sleep(gap)
                pos += size
        self.log.append([self.ms(), "typed", scheme])
        ok, texts = self.check_region(region, want) if region else self.check(base, want)
        if self.mode == "pinyin":
            self.switch("english")
        self.s.ime.update(imeMode=self.mode)
        result = {"timeline": self.log, "verified": ok, "scheme": scheme, "elapsedMs": self.ms()}
        if not ok:
            raise TextInputError("chinese_unverified", "中文输入没有通过核对，未自动修改，请看画面。" +
                                 json.dumps(result, ensure_ascii=False)[:1500])
        return result


class ChineseSafe(Chinese):
    """Chunk-by-chunk Chinese entry. Every chunk is confirmed on screen before the next key:
    a swallowed Space is retried while the candidate row is up, a composition that will not
    commit is cancelled with Esc (nothing inserted), and a wrong first candidate is removed
    (one character per syllable, so the count is exact) and replaced by a verified paste."""

    def confirm(self, region, expect):
        """'ok' | 'composing' | 'wrong' for the text ending in `expect`."""
        end = time.monotonic() + self.t.get("confirmMaxMs", 900) / 1000
        last, since, state = None, time.monotonic(), "wrong"
        while time.monotonic() < end:
            items = self.s.ocr(region)
            items.sort(key=lambda it: (round(it.get("y", 0) / 25), it.get("x", 0)))
            seen = TRAILING_NOISE.sub("", _norm(" ".join(it["text"] for it in items)))
            if seen.endswith(expect):
                return "ok", seen
            state = "composing" if parse_candidate_rows(items) else "wrong"
            if seen != last:
                last, since = seen, time.monotonic()
            elif (time.monotonic() - since) * 1000 >= self.t.get("idleMs", 250):
                break
            time.sleep(0.03)
        return state, last or ""

    def fallback_paste(self, text):
        if self.mode == "pinyin":
            self.switch("english")
            time.sleep(self.t.get("gapMs", 70) / 1000)
        ok, info = paste_confirmed(self.s, text, _state().get("clipboardTuning"))
        self.log.append([self.ms(), "pasted", text, ok])
        if not ok:
            raise TextInputError("fallback_paste_failed",
                                 f"「{text}」改用剪贴板没有通过核对，画面未自动修改，请看画面。")

    def run(self, text):
        state = self.s.ime
        self.mode = state.get("imeMode", "english")
        scheme = self.SCHEMES.get(state.get("chineseGlyph", "双"), "xiaohe")
        gap = self.t.get("gapMs", 70) / 1000
        base = _frame(self.s)
        region, done, confirmed = None, "", False
        try:
            for kind, part in segments(text):
                if kind == "ascii":
                    self.switch("english")
                    self.s.type_ascii(part)
                    done += _norm(part)
                    continue
                if self.mode != "pinyin":
                    self.switch("pinyin")
                if kind == "punct":
                    keys = "".join(PINYIN_PUNCT[ch] for ch in part)
                    for attempt in range(2):
                        self.s.type_ascii(keys)
                        time.sleep(gap)
                        if region is None:
                            region = self.caret_region(base)
                        result, seen = self.confirm(region, done + _norm(part)) if region else ("ok", "")
                        if result == "ok":
                            break
                        if not seen.endswith(done):      # something else changed: stop, do not guess
                            raise TextInputError("chinese_unverified", f"标点「{part}」后画面不符：{seen[-30:]}")
                    else:
                        raise TextInputError("chinese_unverified", f"标点「{part}」两次都没有出现。")
                    done += _norm(part)
                    continue
                syllables = pinyin_fast(part)
                pos = 0
                while pos < len(part):
                    size = min(self.t.get("chunk", 4), len(part) - pos)
                    chunk, sy = part[pos:pos + size], syllables[pos:pos + size]
                    letters = self.encode(sy, scheme) or self.encode(sy, "full")
                    self.s.type_ascii(letters)
                    started = time.monotonic()
                    if not confirmed:
                        glyph = self.bar_glyph()
                        self.log.append([self.ms(), "glyph", glyph])
                        if glyph is None:
                            self.raw_retries = getattr(self, "raw_retries", 0) + 1
                            if self.raw_retries > 1:
                                raise TextInputError("no_chinese_source", "切换后底栏仍没有中文输入法图标，已停止。")
                            for _ in letters:
                                self.s.key("backspace")
                            self.mode = "english"
                            self.switch("pinyin")
                            time.sleep(gap)
                            base, region = _frame(self.s), None
                            continue
                        self.s.ime.update(chineseGlyph=glyph)
                        confirmed = True
                        if self.SCHEMES[glyph] != scheme:
                            self.s.key("escape")
                            scheme = self.SCHEMES[glyph]
                            time.sleep(gap)
                            continue
                    if region is None:
                        region = self.caret_region(base)
                    left = gap - (time.monotonic() - started)
                    if left > 0:
                        time.sleep(left)
                    self.s.key("space")
                    time.sleep(gap)
                    expect = done + chunk
                    if region is None:
                        self.s.key("escape")
                        raise TextInputError("chinese_unverified", "找不到候选栏位置，已取消这次输入。")
                    result, seen = self.confirm(region, expect)
                    if result == "composing":
                        self.s.key("space")
                        self.log.append([self.ms(), "respace"])
                        time.sleep(gap)
                        result, seen = self.confirm(region, expect)
                        if result == "composing":
                            self.s.key("escape")       # cancel: the composition never reached the text
                            time.sleep(gap)
                            self.fallback_paste(chunk)
                            result = "ok"
                    if result == "wrong":
                        tail = seen[-len(chunk):] if len(seen) >= len(chunk) else ""
                        if seen[:-len(chunk)].endswith(done[-8:] if done else "") and tail and all(CJK.match(c) for c in tail):
                            for _ in chunk:          # exactly one character per syllable was committed
                                self.s.key("backspace")
                            self.log.append([self.ms(), "removed", tail])
                            time.sleep(gap)
                            self.fallback_paste(chunk)
                        else:
                            raise TextInputError("chinese_unverified",
                                                 f"「{chunk}」上屏内容不符且无法确定范围，未自动修改：{seen[-30:]}")
                    self.log.append([self.ms(), "chunk", chunk])
                    done += chunk
                    pos += size
                    if self.mode != "pinyin" and pos < len(part):
                        self.switch("pinyin")
        except Exception as error:
            # Cancel any open composition first: switching sources would commit its raw letters.
            try:
                self.s.key("escape")
            except Exception:
                pass
            raise TextInputError(getattr(error, "code", "chinese_failed"),
                                 f"{error} 时间线：{json.dumps(self.log, ensure_ascii=False)[-1200:]}") from error
        finally:
            if self.mode == "pinyin":
                self.switch("english")
            self.s.ime.update(imeMode=self.mode)
        return {"timeline": self.log, "verified": True, "scheme": scheme, "elapsedMs": self.ms()}


class ChineseExact(ChineseSafe):
    """Nothing reaches the text unless it is the exact target. After the codes are typed, the
    candidate row is read twice: once as shown (candidates 2-9 plain, 1 highlighted) and once
    after Right moves the highlight to 2 (candidate 1 plain). A candidate equal to the target,
    or to its longest prefix, is chosen by its number key; otherwise Esc cancels the
    composition and that part is pasted (paste is verified exactly). No deletions, ever."""

    def check_region(self, region, want):
        """Read-only check (no extra keys): 'ok', or the text seen."""
        end = time.monotonic() + self.t.get("checkMaxMs", 1500) / 1000
        last, since, text = None, time.monotonic(), ""
        while time.monotonic() < end:
            items = self.s.ocr(region)
            items.sort(key=lambda it: (round(it.get("y", 0) / 25), it.get("x", 0)))
            text = " ".join(it["text"] for it in items)
            seen = TRAILING_NOISE.sub("", _norm(text))
            at = seen.rfind(want)
            # The target, followed by nothing but toast or punctuation residue (no Han characters).
            if at >= 0 and not any(CJK.match(c) for c in seen[at + len(want):]):
                self.log.append([self.ms(), "check", "ok"])
                return True, [text]
            if seen != last:
                last, since = seen, time.monotonic()
            elif (time.monotonic() - since) * 1000 >= self.t.get("idleMs", 300):
                break
            time.sleep(0.03)
        self.log.append([self.ms(), "check", text[-40:]])
        return False, [text]

    def find_row(self, base):
        """Locate the numbered candidate row from the change the codes made."""
        end = time.monotonic() + self.t.get("rowWaitMs", 1200) / 1000
        cached = self.s.ime.get("candidateRow")
        while time.monotonic() < end:
            if cached:
                items = self.s.ocr(cached)
                rows = [it for it in items if CAND.search(it["text"].translate(CIRCLED))]
                if parse_candidate_rows(items) and rows:
                    self.s.ime.update(candidateLeft=min(it.get("x", 0) for it in rows))
                    return cached
            frame = _frame(self.s)
            for box in _diff_bands(base, frame, limit=4):
                if box[2] - box[0] < 48:
                    continue
                items = self.s.ocr([0, max(0, box[1] - 10), self.s.width, min(self.s.height, box[3] + 10)])
                rows = [it for it in items if CAND.search(it["text"].translate(CIRCLED))]
                if parse_candidate_rows(items) and rows:
                    top = min(it.get("y", 0) for it in rows)
                    bottom = max(it.get("y", 0) + it.get("height", 40) for it in rows)
                    left = min(it.get("x", 0) for it in rows)
                    row = [0, max(0, top - 14), self.s.width, min(self.s.height, bottom + 14)]
                    self.s.ime.update(candidateRow=row, candidateLeft=left)
                    return row
            time.sleep(0.03)
        return None

    def read_row(self, row, differ_from=None):
        """Several reads of the candidate row, merged by vote per number: OCR sometimes drops an
        entry (a lone 一) in one read and gets it in the next."""
        dash = str.maketrans({"—": "一", "－": "一", "-": "一", "–": "一", "ー": "一", "_": "一"})
        end = time.monotonic() + self.t.get("readWaitMs", 900) / 1000
        reads = []
        while time.monotonic() < end and len(reads) < self.t.get("rowReads", 3):
            found = parse_candidate_rows(self.s.ocr(row))
            if found and found != differ_from:
                reads.append({k: v.translate(dash) for k, v in found.items()})
            time.sleep(0.03)
        if not reads:
            return None
        votes = {}
        for found in reads:
            for k, v in found.items():
                votes.setdefault(k, {}).setdefault(v, 0)
                votes[k][v] += 1
        return {k: max(c.items(), key=lambda kv: kv[1])[0] for k, c in votes.items()}

    def choose(self, row, rest, previous=None):
        first = self.read_row(row, differ_from=previous)
        if not first:
            return None, None
        self.s.key("right")                       # highlight moves to 2: candidate 1 is plain now
        time.sleep(self.t.get("afterRightMs", 120) / 1000)
        second = self.read_row(row, differ_from=first) or {}
        # OCR reads the character 一 as a dash.
        dash = str.maketrans({"—": "一", "－": "一", "-": "一", "–": "一", "ー": "一", "_": "一"})
        first = {k: v.translate(dash) for k, v in first.items()}
        second = {k: v.translate(dash) for k, v in second.items()}
        merged = dict(first)
        if 1 in second:
            merged[1] = second[1]
        else:
            merged.pop(1, None)                   # never trust the highlighted read of candidate 1
        best = None
        for number, text in merged.items():
            if text and rest.startswith(text) and (best is None or len(text) > len(best[1])):
                best = (number, text)
        self.log.append([self.ms(), "row", {k: v for k, v in sorted(merged.items())}, best])
        return best, first

    def run(self, text):
        initial_glyph = self.bar_glyph(wait_ms=0)
        self.mode = "pinyin" if initial_glyph else "english"
        scheme = self.SCHEMES.get(initial_glyph)
        gap = self.t.get("gapMs", 70) / 1000
        done = ""
        safe_to_restore = True

        def chinese_source():
            if self.mode != "pinyin":
                self.switch("pinyin")
                time.sleep(gap)
            glyph = self.bar_glyph()
            if glyph is None:
                raise TextInputError("no_chinese_source", "无法核实当前设备的中文输入法图标，请使用剪贴板方式。")
            self.s.ime["chineseGlyph"] = glyph
            return self.SCHEMES[glyph]
        try:
            for kind, part in segments(text):
                if kind == "ascii":
                    self.switch("english")
                    self.s.type_ascii(part)
                    done += part
                    continue
                if kind == "punct":
                    scheme = chinese_source()
                    self.s.type_ascii("".join(PINYIN_PUNCT[ch] for ch in part))
                    time.sleep(gap)
                    done += part
                    continue
                syllables = pinyin_fast(part)
                pos = 0
                while pos < len(part):
                    scheme = chinese_source()
                    size = min(self.t.get("chunk", 8), len(part) - pos)
                    chunk, sy = part[pos:pos + size], syllables[pos:pos + size]
                    base = _frame(self.s)
                    letters = self.encode(sy, scheme) or self.encode(sy, "full")
                    self.s.type_ascii(letters)
                    row = self.find_row(base)
                    rest, shown = chunk, None
                    while rest:
                        best = None
                        if row:
                            # After a partial pick the row must redraw before it is read again.
                            best, shown = self.choose(row, rest, previous=shown)
                        if not best:
                            self.s.key("escape")        # cancel: the composition never reached the text
                            time.sleep(gap)
                            self.fallback_paste(rest)
                            self.mode = "english"
                            break
                        self.s.key(str(best[0]))
                        rest = rest[len(best[1]):]
                        time.sleep(gap)
                    done += chunk
                    pos += size
            row = self.s.ime.get("candidateRow")
            verified = None
            if row:
                # The text line just above the row, from a little left of where the row starts:
                # a sidebar on the same rows (Notes' list) stays out.
                left = max(0, int(self.s.ime.get("candidateLeft", 0)) - self.t.get("lineLeft", 160))
                # iOS shows the row below the line, or above it near the bottom of the screen:
                # look on both sides (the row itself is gone once everything is committed).
                line = [left, max(0, row[1] - self.t.get("above", 180)), self.s.width,
                        min(self.s.height, row[3] + self.t.get("below", 180))]
                want = _norm(text)
                ok, texts = self.check_region(line, want)
                seen = TRAILING_NOISE.sub("", _norm(texts[0])) if texts else ""
                if not ok and want and want[-1] in PINYIN_PUNCT and seen.endswith(want[:-1]):
                    # Only the final punctuation is missing (the IME dropped the key): add exactly it.
                    if self.mode != "pinyin":
                        self.switch("pinyin")
                        time.sleep(gap)
                    self.s.type_ascii(PINYIN_PUNCT[want[-1]])
                    time.sleep(gap)
                    ok, texts = self.check_region(line, want)
                if ok:
                    verified = True
                else:
                    # Every character was chosen by an exact match of its candidate. Only text on
                    # screen that contradicts the target fails the call; a line OCR cannot read
                    # (a lone character) stays "selection-verified".
                    tail_seen = seen[-max(len(want), 1):]
                    contradicts = any(CJK.match(c) for c in tail_seen) and not want.endswith(tail_seen[-1:])
                    verified = False if contradicts else "selection"
        except Exception as error:
            safe_to_restore = getattr(error, "code", None) not in {
                "text_focus_changed", "text_source_changed", "calibration_required", "capture_unavailable",
                "clipboard_not_synced", "fallback_paste_failed", "destination_paste_unverified"
            }
            if safe_to_restore and self.s.ime.get("candidateRow") and self.read_row(self.s.ime["candidateRow"]):
                self.s.key("escape")
            raise TextInputError(getattr(error, "code", "chinese_failed"),
                                 f"{error} 时间线：{json.dumps(self.log, ensure_ascii=False)[-1200:]}") from error
        finally:
            if safe_to_restore and self.mode == "pinyin" and not initial_glyph:
                self.switch("english")
                # A key right after Ctrl-Space can be swallowed while the source changes.
                time.sleep(self.t.get("afterSwitchMs", 150) / 1000)
            self.s.ime.update(imeMode=self.mode)
        return {"timeline": self.log, "scheme": scheme, "verified": verified, "elapsedMs": self.ms()}
