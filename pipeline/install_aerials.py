#!/usr/bin/env python3
"""LiveDesk's video pipeline: native macOS Aerial wallpapers from your videos.

Converts the .mp4 files Wallspace downloads (and videos you add by hand) into
240 fps HEVC .mov files with the same temporal-layer structure as Apple's
aerials (see convert()), and keeps a "Wallspace Aerial" category in the system
Aerials catalog (entries.json), so they work on the lock screen too. It also
writes library.json, the catalog LiveDesk reads.

Requires ffmpeg with libx265 (Homebrew). LiveDesk ships this script and the
tag_temporal tool inside the app bundle; data lives in LIVEDESK_DATA
(default ~/Pictures/Wallspace-Aerials).

Usage:
  install_aerials.py [--json]                      import / refresh everything
  install_aerials.py variant --key K [--vf F] [--start S] [--length L]
                     [--speed X] [--label NAME] [--json]
                                                   lock-screen version of K
                                                   with adjustments baked in
  install_aerials.py desktop30 --key K [--json]    30 fps desktop copy of K
  install_aerials.py remove --key K [--json]       move K to the Trash and
                                                   never re-import it
  install_aerials.py --remove                      remove the whole category
With --json every step is printed as one JSON object per line (for the app).
"""
import argparse
import json
import os
import shutil
import subprocess
import sys
import threading
import time
import uuid
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

HOME = Path.home()
SRC = HOME / "Library/Caches/Wallspace/Wallpapers"
HERE = Path(__file__).resolve().parent
# Library data (converted videos, thumbnails, proxies, catalogs).
BASE = Path(os.environ.get("LIVEDESK_DATA") or HOME / "Pictures/Wallspace-Aerials")
STORE_VIDEOS = BASE / "videos"
STORE_THUMBS = BASE / "thumbnails"
# Light 720p copies for previews inside the app (cards, panels, menu bar).
PROXIES = BASE / "proxies"
# 30 fps copies at full resolution, used on the desktop when the 30 fps limit is on.
DESKTOP30 = BASE / "desktop30"
# Hard links to Wallspace's .mp4 files (no extra space; they survive if
# Wallspace clears its cache) plus copies of videos added by hand.
SOURCE_DIR = BASE / "source"
LIBRARY = BASE / "library.json"
META = BASE / "meta.json"          # titles/loops for videos added by hand
IGNORED = BASE / "ignored.json"    # keys removed by the user: never re-imported
VARIANTS = BASE / "variants.json"  # lock-screen versions with adjustments baked in
AERIALS = HOME / "Library/Application Support/com.apple.wallpaper/aerials"
ENTRIES = AERIALS / "manifest/entries.json"
# Re-muxer that writes Apple's temporal-layer tables (next to this script).
TOOL = Path(os.environ.get("LIVEDESK_TOOL") or HERE / "tag_temporal")

NS = uuid.UUID("6f1c2b52-8d0e-4a51-9a39-5a11c0de0001")
CATEGORY_ID = str(uuid.uuid5(NS, "wallspace-category")).upper()
SUBCATEGORY_ID = str(uuid.uuid5(NS, "wallspace-subcategory")).upper()

TITLES = {
    "137995693866165": "Samurai Blue Moon",
    "178918922912943": "Elegant Black Katana",
    "227566416276736": "Ink Samurai",
    "343661413658637": "Silver Smoke",
    "345697167579623": "Samurai on the Hill",
    "498380896042487": "Clone Trooper Helmet in Snow",
    "666010946456478": "Wandering Samurai",
    "672917618848127": "Monochrome Spider Man",
    "715845593555478": "Samurai in the Forest",
    "738278951636519": "Mysterious Woman With Black Hole",
    "800296666312158": "Lone Samurai Under Moon",
    "824988850644325": "Digital Vortex Design",
    "894294784098164": "Misty Pine Forest",
}

# Clips whose file is the same loop repeated several times: keep one loop (seconds).
LOOP = {
    "738278951636519": 10.0,  # 60 s file = the same 10 s repeated 6 times
}

# Apple's aerials are 240 fps HEVC with 5 temporal sub-layers (dyadic GOP of 16:
# 15/30/60/120/240 fps). The wallpaper player drops/adds layers to slow the
# video down to a still when you unlock; without them the ramp-down fails and
# the desktop ends up blank. x265 builds the same layer structure; frames are
# duplicated up to 240 fps, so the extra layers cost almost no space.
X265 = ":".join([
    "temporal-layers=5", "bframes=15", "b-adapt=0", "b-pyramid=1", "rc-lookahead=20",
    "keyint=1200", "min-keyint=1200", "scenecut=0", "open-gop=0", "log-level=error",
])

JSON_MODE = False
_print_lock = threading.Lock()


def emit(**event):
    with _print_lock:
        if JSON_MODE:
            print(json.dumps(event, ensure_ascii=False), flush=True)
        elif event.get("event") in ("done", "finished", "variant", "removed", "error"):
            print(" ".join(f"{k}={v}" for k, v in event.items()), flush=True)


def load_json(path, default):
    try:
        return json.loads(path.read_text())
    except (OSError, ValueError):
        return default


def save_json(path, data):
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(json.dumps(data, indent=2, ensure_ascii=False))
    tmp.replace(path)


def title_for(key):
    return load_json(META, {}).get(key, {}).get("title") or TITLES.get(key) or f"Wallspace {key}"


def loop_for(key):
    meta = load_json(META, {}).get(key, {})
    return meta.get("loop", LOOP.get(key))


def origin_for(key):
    return load_json(META, {}).get(key, {}).get("origin", "wallspace")


def asset_id(key):
    return str(uuid.uuid5(NS, key)).upper()


def ensure_tool():
    src = TOOL.with_suffix(".swift")
    if TOOL.exists() and (not src.exists() or TOOL.stat().st_mtime >= src.stat().st_mtime):
        return
    if not src.exists():
        raise RuntimeError(f"missing {TOOL}")
    subprocess.run(["xcrun", "swiftc", "-O", "-o", str(TOOL), str(src)], check=True)


def media_duration(path):
    out = subprocess.run(["ffprobe", "-v", "error", "-show_entries", "format=duration",
                          "-of", "csv=p=0", str(path)], capture_output=True, text=True).stdout
    try:
        return float(out.strip())
    except ValueError:
        return 0.0


def run_ffmpeg(cmd, job, out_seconds):
    """Run ffmpeg with machine-readable progress and emit fractions."""
    p = subprocess.Popen(cmd + ["-progress", "pipe:1", "-nostats"],
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    last = 0.0
    for line in p.stdout:
        if line.startswith("out_time_us="):
            try:
                t = int(line.split("=", 1)[1]) / 1e6
            except ValueError:
                continue
            frac = max(0.0, min(0.97, t / out_seconds)) if out_seconds > 0 else 0.0
            if frac - last >= 0.02:
                last = frac
                emit(event="progress", job=job, fraction=round(frac, 3))
    err = p.stderr.read()
    if p.wait() != 0:
        raise RuntimeError(err.strip()[-400:] or "ffmpeg failed")


def convert(src, dst, job, vf="", start=None, length=None, speed=1.0):
    raw = dst.with_suffix(".x265.mov")
    tmp = dst.with_suffix(".part.mov")
    trim = []
    if start:
        trim += ["-ss", f"{start:.3f}"]
    if length:
        trim += ["-t", f"{length:.3f}"]
    filters = [f for f in (vf, f"setpts=PTS/{speed:.4f}" if abs(speed - 1) > 1e-3 else "",
                           "fps=240", "format=yuv420p") if f]
    out_seconds = (length or max(0.0, media_duration(src) - (start or 0))) / speed
    run_ffmpeg(["ffmpeg", "-v", "error", "-y", *trim, "-i", str(src), "-map", "0:v:0", "-an",
                "-vf", ",".join(filters), "-c:v", "libx265", "-preset", "faster",
                "-crf", "20", "-x265-params", X265,
                # libx265 reports wrong DTS with a 4-level B pyramid; rebuild them
                # (uniform, 4 frames of reorder delay) and keep the encoder's PTS.
                "-bsf:v", "setts=pts=PTS:dts=(N-4)/(240*TB)",
                "-tag:v", "hvc1", str(raw)], job, out_seconds)
    # Re-mux through AVAssetWriter with per-sample temporal level info, which
    # makes it write the 'tscl'/'tsas'/'sdtp' tables the wallpaper player reads.
    subprocess.run([str(TOOL), str(raw), str(tmp)], check=True, stdout=subprocess.DEVNULL)
    raw.unlink()
    tmp.rename(dst)


def thumbnail(src, dst):
    subprocess.run(
        ["ffmpeg", "-v", "error", "-y", "-ss", "3", "-i", str(src),
         "-frames:v", "1", "-vf",
         "scale=428:260:force_original_aspect_ratio=increase,crop=428:260",
         str(dst)], check=True)


def proxy(src, dst):
    """720p, at most 30 fps, hardware HEVC: cheap to decode in small views."""
    tmp = dst.with_suffix(".part.mp4")
    subprocess.run(
        ["ffmpeg", "-v", "error", "-y", "-i", str(src), "-map", "0:v:0", "-an",
         "-vf", "scale=1280:-2", "-fpsmax", "30", "-c:v", "hevc_videotoolbox",
         "-b:v", "2500k", "-tag:v", "hvc1", "-movflags", "+faststart", str(tmp)], check=True)
    tmp.rename(dst)


def media_fps(path):
    out = subprocess.run(["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
                          "stream=r_frame_rate,width,height", "-of", "csv=p=0", str(path)],
                         capture_output=True, text=True).stdout.strip().split(",")
    try:
        w, h, rate = int(out[0]), int(out[1]), out[2]
        num, den = rate.split("/")
        return float(num) / float(den), w, h
    except (ValueError, IndexError):
        return 0.0, 0, 0


def link(src, dst):
    if dst.exists() or dst.is_symlink():
        if dst.exists() and os.path.samefile(src, dst):
            return
        dst.unlink()
    try:
        os.link(src, dst)
    except OSError:
        shutil.copy2(src, dst)


def to_trash(path):
    if not path.exists():
        return
    trash = HOME / ".Trash"
    dest = trash / path.name
    if dest.exists():
        dest = trash / f"{path.stem} {time.strftime('%H.%M.%S')}{path.suffix}"
    shutil.move(str(path), str(dest))


def restart_agent():
    subprocess.run(["killall", "WallpaperAgent"], capture_output=True)


def gather_sources():
    """Link Wallspace's downloads into source/ and list every source video."""
    SOURCE_DIR.mkdir(exist_ok=True)
    ignored = set(load_json(IGNORED, []))
    for mp4 in SRC.glob("*.mp4"):
        if mp4.stem not in ignored:
            link(mp4, SOURCE_DIR / mp4.name)
    return sorted(p for p in SOURCE_DIR.iterdir()
                  if p.suffix.lower() in (".mp4", ".mov", ".m4v") and p.stem not in ignored)


def rebuild(sources):
    """Rewrite our category in entries.json and LiveDesk's library.json."""
    entries = json.loads(ENTRIES.read_text())
    entries["categories"] = [c for c in entries["categories"] if c["id"] != CATEGORY_ID]
    entries["assets"] = [a for a in entries["assets"] if CATEGORY_ID not in a.get("categories", [])]
    (AERIALS / "videos").mkdir(exist_ok=True)
    (AERIALS / "thumbnails").mkdir(exist_ok=True)

    def asset(aid, title, png, mov, order, top_level):
        link(mov, AERIALS / "videos" / mov.name)
        if png.exists():
            link(png, AERIALS / "thumbnails" / f"{aid}.png")
        return {
            "id": aid, "shotID": f"LIVEDESK_{aid[:8]}", "localizedNameKey": title,
            "accessibilityLabel": title, "previewImage": png.as_uri(), "previewImage-900x580": "",
            "url-4K-SDR-240FPS": mov.as_uri(), "includeInShuffle": top_level,
            "showInTopLevel": top_level, "preferredOrder": order,
            "categories": [CATEGORY_ID], "subcategories": [SUBCATEGORY_ID], "pointsOfInterest": {},
        }

    assets, library = [], []
    PROXIES.mkdir(exist_ok=True)
    for order, src in enumerate(sources):
        key, aid = src.stem, asset_id(src.stem)
        mov, png = STORE_VIDEOS / f"{aid}.mov", STORE_THUMBS / f"{aid}.png"
        prx = PROXIES / f"{aid}.mp4"
        if not png.exists():
            try:
                thumbnail(src, png)
            except subprocess.CalledProcessError:
                pass
        if not prx.exists():
            try:
                proxy(src, prx)
            except subprocess.CalledProcessError:
                pass
        if mov.exists():
            assets.append(asset(aid, title_for(key), png, mov, order, True))
        library.append({
            "id": aid, "key": key, "title": title_for(key), "video": str(src),
            "loop": loop_for(key), "thumbnail": str(png), "origin": origin_for(key),
            "aerialReady": mov.exists(), "proxy": str(prx) if prx.exists() else None,
            "desktop30": str(DESKTOP30 / f"{aid}.mp4") if (DESKTOP30 / f"{aid}.mp4").exists() else None,
        })

    keys = {s.stem for s in sources}
    for vid, v in load_json(VARIANTS, {}).items():
        mov = STORE_VIDEOS / f"{vid}.mov"
        if v.get("key") in keys and mov.exists():
            png = STORE_THUMBS / f"{asset_id(v['key'])}.png"
            label = v.get("label") or "personalizzato"
            assets.append(asset(vid, f"{title_for(v['key'])} · {label}", png, mov, 1000, False))

    if assets:
        entries["categories"].append({
            "id": CATEGORY_ID, "representativeAssetID": assets[0]["id"],
            "localizedNameKey": "Wallspace Aerial",
            "localizedDescriptionKey": "Animated wallpapers managed by LiveDesk",
            "previewImage": assets[0]["previewImage"],
            "preferredOrder": max(c.get("preferredOrder", 0) for c in entries["categories"]) + 1,
            "subcategories": [{
                "id": SUBCATEGORY_ID, "representativeAssetID": assets[0]["id"],
                "localizedNameKey": "Wallspace Aerial",
                "localizedDescriptionKey": "Animated wallpapers managed by LiveDesk",
                "previewImage": "", "preferredOrder": 0,
            }],
        })
        entries["assets"].extend(assets)
    save_json(ENTRIES, entries)
    save_json(LIBRARY, library)
    restart_agent()


def cmd_import():
    STORE_VIDEOS.mkdir(parents=True, exist_ok=True)
    STORE_THUMBS.mkdir(parents=True, exist_ok=True)
    sources = gather_sources()
    todo = [s for s in sources if not (STORE_VIDEOS / f"{asset_id(s.stem)}.mov").exists()]
    emit(event="plan", jobs=[{"job": s.stem, "title": title_for(s.stem)} for s in todo])
    # Thumbnails first, so new wallpapers show up in the app straight away.
    for s in todo:
        png = STORE_THUMBS / f"{asset_id(s.stem)}.png"
        if not png.exists():
            try:
                thumbnail(s, png)
            except subprocess.CalledProcessError:
                pass
    if todo:
        rebuild(sources)
        ensure_tool()

        def job(src):
            key = src.stem
            emit(event="start", job=key, title=title_for(key))
            try:
                loop = loop_for(key)
                convert(src, STORE_VIDEOS / f"{asset_id(key)}.mov", key, length=loop)
                emit(event="done", job=key, title=title_for(key))
            except Exception as e:  # keep going with the others
                emit(event="error", job=key, message=str(e))

        # x265 is already multi-threaded; two encodes at once keep all cores busy.
        with ThreadPoolExecutor(max_workers=2) as pool:
            list(pool.map(job, todo))
    rebuild(sources)
    emit(event="finished", count=len(sources), converted=len(todo))


def cmd_variant(a):
    sources = {s.stem: s for s in gather_sources()}
    src = sources.get(a.key)
    if not src:
        emit(event="error", job=a.key, message="video not found")
        sys.exit(1)
    spec = f"variant|{a.key}|{a.vf}|{a.start}|{a.length}|{a.speed}"
    vid = str(uuid.uuid5(NS, spec)).upper()
    job = f"variant-{a.key}"
    mov = STORE_VIDEOS / f"{vid}.mov"
    variants = load_json(VARIANTS, {})
    if not mov.exists():
        ensure_tool()
        emit(event="start", job=job, title=title_for(a.key))
        try:
            convert(src, mov, job, vf=a.vf, start=a.start, length=a.length, speed=a.speed)
        except Exception as e:
            emit(event="error", job=job, message=str(e))
            sys.exit(1)
    # Only the newest version of each wallpaper is kept.
    for old, v in list(variants.items()):
        if v.get("key") == a.key and old != vid:
            to_trash(STORE_VIDEOS / f"{old}.mov")
            (AERIALS / "videos" / f"{old}.mov").unlink(missing_ok=True)
            del variants[old]
    variants[vid] = {"key": a.key, "label": a.label, "vf": a.vf, "start": a.start,
                     "length": a.length, "speed": a.speed}
    save_json(VARIANTS, variants)
    rebuild(list(sources.values()))
    emit(event="variant", job=job, id=vid)


def cmd_desktop30(key):
    """Full-resolution 30 fps copy (hardware HEVC) for videos above 30 fps."""
    src = {s.stem: s for s in gather_sources()}.get(key)
    if not src:
        emit(event="error", job=f"desk30-{key}", message="video not found")
        sys.exit(1)
    DESKTOP30.mkdir(exist_ok=True)
    dst = DESKTOP30 / f"{asset_id(key)}.mp4"
    job = f"desk30-{key}"
    fps, w, h = media_fps(src)
    if fps <= 30.5:
        emit(event="desktop30", job=job, path=None)
        return
    if not dst.exists():
        emit(event="start", job=job, title=title_for(key))
        tmp = dst.with_suffix(".part.mp4")
        bitrate = int(w * h * 30 * 0.05)
        try:
            run_ffmpeg(["ffmpeg", "-v", "error", "-y", "-hwaccel", "videotoolbox", "-i", str(src),
                        "-map", "0:v:0", "-an", "-vf", "fps=30", "-c:v", "hevc_videotoolbox",
                        "-b:v", str(bitrate), "-tag:v", "hvc1", "-movflags", "+faststart", str(tmp)],
                       job, media_duration(src))
        except Exception as e:
            emit(event="error", job=job, message=str(e))
            sys.exit(1)
        tmp.rename(dst)
    emit(event="desktop30", job=job, path=str(dst))


def cmd_remove(key):
    ignored = load_json(IGNORED, [])
    if key not in ignored:
        ignored.append(key)
        save_json(IGNORED, ignored)
    aid = asset_id(key)
    for f in SOURCE_DIR.glob(f"{key}.*"):
        to_trash(f)
    to_trash(STORE_VIDEOS / f"{aid}.mov")
    to_trash(STORE_THUMBS / f"{aid}.png")
    to_trash(PROXIES / f"{aid}.mp4")
    to_trash(DESKTOP30 / f"{aid}.mp4")
    (AERIALS / "videos" / f"{aid}.mov").unlink(missing_ok=True)
    (AERIALS / "thumbnails" / f"{aid}.png").unlink(missing_ok=True)
    variants = load_json(VARIANTS, {})
    for vid, v in list(variants.items()):
        if v.get("key") == key:
            to_trash(STORE_VIDEOS / f"{vid}.mov")
            (AERIALS / "videos" / f"{vid}.mov").unlink(missing_ok=True)
            del variants[vid]
    save_json(VARIANTS, variants)
    meta = load_json(META, {})
    meta.pop(key, None)
    save_json(META, meta)
    rebuild(gather_sources())
    emit(event="removed", job=key)


def cmd_remove_category():
    entries = json.loads(ENTRIES.read_text())
    entries["categories"] = [c for c in entries["categories"] if c["id"] != CATEGORY_ID]
    entries["assets"] = [a for a in entries["assets"] if CATEGORY_ID not in a.get("categories", [])]
    for f in STORE_VIDEOS.glob("*.mov"):
        (AERIALS / "videos" / f.name).unlink(missing_ok=True)
        (AERIALS / "thumbnails" / (f.stem + ".png")).unlink(missing_ok=True)
    save_json(ENTRIES, entries)
    restart_agent()
    print("Removed the Wallspace category.")


def main():
    global JSON_MODE
    if "--remove" in sys.argv[1:2]:
        return cmd_remove_category()
    p = argparse.ArgumentParser(description="LiveDesk video pipeline")
    p.add_argument("--json", action="store_true")
    sub = p.add_subparsers(dest="cmd")
    v = sub.add_parser("variant")
    v.add_argument("--key", required=True)
    v.add_argument("--vf", default="")
    v.add_argument("--start", type=float, default=None)
    v.add_argument("--length", type=float, default=None)
    v.add_argument("--speed", type=float, default=1.0)
    v.add_argument("--label", default="personalizzato")
    v.add_argument("--json", action="store_true")
    d = sub.add_parser("desktop30")
    d.add_argument("--key", required=True)
    d.add_argument("--json", action="store_true")
    r = sub.add_parser("remove")
    r.add_argument("--key", required=True)
    r.add_argument("--json", action="store_true")
    a = p.parse_args()
    JSON_MODE = a.json
    if a.cmd == "variant":
        cmd_variant(a)
    elif a.cmd == "desktop30":
        cmd_desktop30(a.key)
    elif a.cmd == "remove":
        cmd_remove(a.key)
    else:
        cmd_import()


if __name__ == "__main__":
    main()
