#!/usr/bin/env bash
# Star Labs External Display Diagnostics v0.4.0
# Run from a terminal in the affected graphical desktop, without sudo.
# Requires Python 3.8+. Optional desktop tools improve the information available.
# Reads diagnostic data and writes one report; it does not change display settings.
if ! command -v python3 >/dev/null 2>&1; then
    printf '%s\n' 'Python 3 is required to run display diagnostics.' >&2
    exit 1
fi
exec python3 - "$@" <<'STAR_LABS_DISPLAY_DIAGNOSTICS_PYTHON'
#!/usr/bin/env python3
"""Star Labs display diagnostics. Read-only apart from its report file.

The script uses Linux DRM connector data and, where available, the active
session's display configuration. It does not install packages or require root.
"""
import argparse
import datetime
import json
import math
import os
import platform
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

VERSION = "0.4.0"
DRM_ROOT = Path("/sys/class/drm")
TYPEC_ROOT = Path("/sys/class/typec")
UNKNOWN = "Not reported"
EDID_HEADER = bytes.fromhex("00ffffffffffff00")
ORIENTATIONS = {0: "Normal", 1: "90 degrees", 2: "180 degrees", 3: "270 degrees",
                4: "Flipped", 5: "Flipped, 90 degrees", 6: "Flipped, 180 degrees",
                7: "Flipped, 270 degrees"}
KNOWN_MANUFACTURERS = {
    "ACR": "Acer", "AOC": "AOC", "APP": "Apple", "AUS": "ASUS",
    "AUO": "AU Optronics", "BNQ": "BenQ", "BOE": "BOE", "DEL": "Dell",
    "GSM": "LG Electronics", "HWP": "HP", "LEN": "Lenovo", "PHL": "Philips",
    "SAM": "Samsung", "SDC": "Samsung Display",
}


def read_text(path):
    try:
        return path.read_text(encoding="utf-8", errors="replace").strip(), None
    except (OSError, ValueError) as exc:
        return None, str(exc)


def command(args, timeout=5):
    if not shutil.which(args[0]):
        return None, "Not installed"
    try:
        env = dict(os.environ, LC_ALL="C")
        proc = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              text=True, errors="replace", timeout=timeout, env=env)
        if proc.returncode:
            detail = proc.stderr.strip() or "exit status {}".format(proc.returncode)
            return None, detail
        return proc.stdout.strip(), None
    except (OSError, subprocess.TimeoutExpired) as exc:
        return None, str(exc)


def clean(value):
    value = "".join(char if char.isprintable() else " " for char in str(value or "")).strip()
    if not value or value.lower() in ("unknown", "(null)", "none", "0x0000"):
        return ""
    return " ".join(value.split())


def detect_session(env=None):
    """Identify the desktop and display session without guessing from DISPLAY."""
    env = os.environ if env is None else env
    desktop = ""
    desktop_source = ""
    for key in ("XDG_CURRENT_DESKTOP", "XDG_SESSION_DESKTOP", "DESKTOP_SESSION"):
        if clean(env.get(key)):
            desktop, desktop_source = clean(env[key]), key
            break
    protocol = clean(env.get("XDG_SESSION_TYPE")).lower()
    protocol_source = "XDG_SESSION_TYPE" if protocol else ""
    session_id = clean(env.get("XDG_SESSION_ID"))
    if (not desktop or not protocol) and re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_-]*", session_id):
        text, error = command(["loginctl", "show-session", session_id, "-p", "Type", "-p", "Desktop"], timeout=3)
        if not error:
            values = dict(line.split("=", 1) for line in text.splitlines() if "=" in line)
            if not desktop and clean(values.get("Desktop")):
                desktop, desktop_source = clean(values["Desktop"]), "loginctl"
            if not protocol and clean(values.get("Type")):
                protocol, protocol_source = clean(values["Type"]).lower(), "loginctl"
    if not protocol and clean(env.get("WAYLAND_DISPLAY")):
        protocol, protocol_source = "wayland", "WAYLAND_DISPLAY (inferred)"
    elif not protocol and clean(env.get("DISPLAY")):
        protocol, protocol_source = "ambiguous", "DISPLAY (inferred)"
    names = {"gnome": "GNOME", "gnome-classic": "GNOME Classic", "kde": "KDE Plasma",
             "plasma": "KDE Plasma", "x-cinnamon": "Cinnamon", "cinnamon": "Cinnamon",
             "xfce": "Xfce", "mate": "MATE", "lxqt": "LXQt", "lxde": "LXDE",
             "budgie": "Budgie", "cosmic": "COSMIC", "pantheon": "Pantheon",
             "unity": "Unity", "deepin": "Deepin", "sway": "Sway", "hyprland": "Hyprland"}
    friendly = next((names[token.lower()] for token in desktop.split(":") if token.lower() in names), "")
    if friendly and desktop.lower() != friendly.lower():
        desktop_name = "{} ({})".format(friendly, desktop)
    else:
        desktop_name = friendly or desktop or UNKNOWN
    if desktop and not friendly and desktop_source in ("XDG_SESSION_DESKTOP", "DESKTOP_SESSION"):
        desktop_name += " (session name; desktop not confirmed)"
    protocol_name = {"wayland": "Wayland", "x11": "X11", "tty": "TTY (text console)",
                     "ambiguous": "X11 or XWayland (not confirmed)"}.get(protocol, protocol or UNKNOWN)
    if protocol_source.endswith("(inferred)") and protocol == "wayland":
        protocol_name += " (inferred)"
    return {"desktop": desktop_name, "desktop_source": desktop_source or UNKNOWN,
            "protocol": protocol, "protocol_name": protocol_name,
            "protocol_source": protocol_source or UNKNOWN,
            "desktop_session": clean(env.get("DESKTOP_SESSION")) or UNKNOWN}


COLOURS = {"heading": "\033[1;36m", "title": "\033[1;34m", "good": "\033[32m",
           "warning": "\033[33m", "error": "\033[31m", "dim": "\033[2m"}


def use_colour(mode, stream, env=None):
    env = os.environ if env is None else env
    if mode == "always":
        return True
    if mode == "never":
        return False
    return bool(stream.isatty() and env.get("TERM", "") != "dumb" and not env.get("NO_COLOR"))


def styled(text, style, enabled):
    return COLOURS[style] + text + "\033[0m" if enabled and style in COLOURS else text


def decode_edid(data):
    """Extract common EDID fields and check structural integrity, not accuracy."""
    result = {"size": len(data), "state": "missing", "problems": []}
    if not data:
        return result
    result["state"] = "invalid"
    if len(data) < 128:
        result["problems"].append("incomplete base block ({} bytes)".format(len(data)))
        return result
    if data[:8] != EDID_HEADER:
        result["problems"].append("invalid EDID header")
    if len(data) % 128:
        result["problems"].append("length is not a multiple of 128 bytes")
    expected = (data[126] + 1) * 128
    if len(data) < expected:
        result["problems"].append("extension blocks are incomplete ({} of {} bytes)".format(len(data), expected))
    if len(data) > expected:
        result["problems"].append("more data than the advertised {} bytes".format(expected))
    for start in range(0, len(data) - 127, 128):
        if sum(data[start:start + 128]) % 256:
            result["problems"].append("checksum failed for block {}".format(start // 128))
    # Valid base identity can still be useful if only an extension is damaged.
    # Do not decode the base fields when its own header or checksum fails.
    if data[:8] != EDID_HEADER or sum(data[:128]) % 256:
        return result
    result["state"] = "invalid" if result["problems"] else "valid"
    code = int.from_bytes(data[8:10], "big")
    letters = ((code >> 10) & 31, (code >> 5) & 31, code & 31)
    result["manufacturer"] = "".join(chr(n + 64) for n in letters) if all(1 <= n <= 26 for n in letters) else ""
    result["product_code"] = "0x{:04X}".format(int.from_bytes(data[10:12], "little"))
    serial = int.from_bytes(data[12:16], "little")
    result["numeric_serial"] = str(serial) if serial not in (0, 0xffffffff) else ""
    result["version"] = "{}.{}".format(data[18], data[19])
    result["input"] = "Digital" if data[20] & 0x80 else "Analogue"
    # 0 and 255 have special meanings and do not represent a manufacture week.
    result["year"] = str(1990 + data[17]) if data[17] not in (0, 255) else ""
    result["week"] = str(data[16]) if 1 <= data[16] <= 53 else ""
    if data[21] and data[22]:
        result["width_mm"], result["height_mm"] = data[21] * 10, data[22] * 10
    for offset in range(54, 126, 18):
        desc = data[offset:offset + 18]
        if desc[:3] == b"\x00\x00\x00":
            text = clean(desc[5:18].decode("ascii", errors="replace").split("\n")[0].replace("\x00", ""))
            if desc[3] == 0xFC and text:
                result["name"] = text
            elif desc[3] == 0xFF and text:
                result["text_serial"] = text
        elif offset == 54:
            width = desc[2] + ((desc[4] & 0xf0) << 4)
            height = desc[5] + ((desc[7] & 0xf0) << 4)
            if width and height:
                result["first_timing"] = "{} x {}".format(width, height)
    return result


def is_internal(name):
    return bool(re.match(r"^(eDP|LVDS|DSI)(?:-|\d|$)", name, re.IGNORECASE))


def is_virtual(name):
    return bool(re.match(r"^(VIRTUAL|WRITEBACK)(?:-|\d|$)", name, re.IGNORECASE))


def connector_kind(name):
    upper = name.upper()
    if upper.startswith("EDP"):
        return "Embedded DisplayPort (built-in panel)"
    if upper.startswith("LVDS"):
        return "LVDS (built-in panel)"
    if upper.startswith("DSI"):
        return "DSI (built-in panel)"
    if upper.startswith("DP-") or upper == "DP":
        return "DisplayPort (may pass through USB-C or a dock)"
    if upper.startswith("HDMI"):
        return "HDMI (driver-reported output)"
    if upper.startswith("DVI"):
        return "DVI"
    if upper.startswith("VGA"):
        return "VGA"
    if upper.startswith("VIRTUAL"):
        return "Virtual output"
    if upper.startswith("WRITEBACK"):
        return "Writeback output"
    return "Driver-reported output"


def collect_connectors(root=DRM_ROOT):
    connectors = []
    try:
        paths = sorted(root.glob("card*-*"))
    except OSError:
        return connectors
    for path in paths:
        if not re.match(r"^card\d+-", path.name):
            continue
        status, status_error = read_text(path / "status")
        if status_error and not (path / "status").exists():
            continue
        name = re.sub(r"^card\d+-", "", path.name)
        info = {"path": path, "full_name": path.name, "name": name,
                "status": status or "unknown", "status_error": status_error,
                "internal": is_internal(name), "virtual": is_virtual(name), "modes": [], "modes_error": None,
                "edid": {"state": "not checked"}, "edid_raw": b"", "desktop": None}
        if status == "connected":
            modes, err = read_text(path / "modes")
            info["modes_error"] = err
            info["modes"] = [line.strip() for line in (modes or "").splitlines() if line.strip()]
            try:
                info["edid_raw"] = (path / "edid").read_bytes()
                info["edid"] = decode_edid(info["edid_raw"])
            except OSError as exc:
                info["edid"] = {"state": "unreadable", "error": str(exc), "size": None}
        connectors.append(info)
    return connectors


def unpack(value):
    if hasattr(value, "unpack"):
        return unpack(value.unpack())
    if isinstance(value, dict):
        return {key: unpack(item) for key, item in value.items()}
    if isinstance(value, (tuple, list)):
        return [unpack(item) for item in value]
    return value


def mode_text(width, height, refresh=None):
    text = "{} x {}".format(width, height)
    if refresh is not None and float(refresh) > 0:
        text += " @ {:.2f} Hz".format(float(refresh))
    return text


def parse_gnome_state(state):
    _serial, monitors, logical_monitors, _properties = unpack(state)
    logical = {}
    for x, y, scale, transform, primary, monitors_on_output, _props in logical_monitors:
        for spec in monitors_on_output:
            logical[spec[0]] = {"scale": float(scale), "primary": bool(primary),
                                "position": "{}, {}".format(x, y),
                                "orientation": ORIENTATIONS.get(transform, "Transform {}".format(transform))}
    outputs = {}
    for identity, modes, properties in monitors:
        connector, vendor, product, serial = identity
        entry = {"name": connector, "vendor": clean(vendor), "product": clean(product),
                 "serial": clean(serial), "display_name": clean(properties.get("display-name", "")),
                 "enabled": connector in logical, "current": "", "preferred": "", "modes": [],
                 "source": "GNOME/Mutter display configuration"}
        if properties.get("width-mm") and properties.get("height-mm"):
            entry["width_mm"], entry["height_mm"] = properties["width-mm"], properties["height-mm"]
        entry.update(logical.get(connector, {}))
        for _mode_id, width, height, refresh, _preferred_scale, _scales, flags in modes:
            description = mode_text(width, height, refresh)
            entry["modes"].append(description + (" [current]" if flags.get("is-current") else "") +
                                  (" [preferred]" if flags.get("is-preferred") else ""))
            if flags.get("is-current"):
                entry["current"] = description
            if flags.get("is-preferred"):
                entry["preferred"] = description
        outputs[connector] = entry
    return outputs


def query_gnome():
    if not os.environ.get("DBUS_SESSION_BUS_ADDRESS"):
        return None, "No desktop session bus was available."
    try:
        import gi
        from gi.repository import Gio
        bus = Gio.bus_get_sync(Gio.BusType.SESSION, None)
        result = bus.call_sync("org.gnome.Mutter.DisplayConfig", "/org/gnome/Mutter/DisplayConfig",
                               "org.gnome.Mutter.DisplayConfig", "GetCurrentState", None, None,
                               Gio.DBusCallFlags.NONE, 3000, None)
        return parse_gnome_state(result), None
    except Exception as exc:
        return None, "GNOME/Mutter display query unavailable: {}".format(exc)


def parse_xrandr(text):
    outputs = {}
    current = None
    for line in text.splitlines():
        header = re.match(r"^(\S+)\s+(connected|disconnected)\b(.*)$", line)
        if header:
            current = None
            name, state, tail = header.groups()
            if state != "connected":
                continue
            geom = re.search(r"\b(\d+)x(\d+)([+-]\d+)([+-]\d+)", tail)
            current = {"name": name, "enabled": bool(geom), "current": "", "preferred": "",
                       "primary": bool(re.search(r"\bprimary\b", tail)), "modes": [],
                       "source": "X11 xrandr"}
            if geom:
                current["position"] = "{}, {}".format(int(geom.group(3)), int(geom.group(4)))
                after = tail[geom.end():]
                orient = re.match(r"\s+(left|right|inverted)\s+\(", after)
                current["orientation"] = {"left": "90 degrees", "right": "270 degrees",
                                          "inverted": "180 degrees"}.get(orient.group(1) if orient else "", "Normal")
            size = re.search(r"\b(\d+)mm\s+x\s+(\d+)mm\b", tail)
            if size:
                current["width_mm"], current["height_mm"] = int(size.group(1)), int(size.group(2))
            outputs[name] = current
            continue
        if current is None:
            continue
        mode = re.match(r"^\s+(\d+)x(\d+)(?:i)?\s+(.*)$", line)
        if not mode:
            continue
        width, height, rates = mode.groups()
        for token in rates.split():
            rate = re.match(r"^(\d+(?:\.\d+)?)([+*]*)$", token)
            if not rate:
                continue
            desc = mode_text(width, height, float(rate.group(1)))
            flags = rate.group(2)
            current["modes"].append(desc + (" [current]" if "*" in flags else "") +
                                    (" [preferred]" if "+" in flags else ""))
            if "*" in flags:
                current["current"] = desc
            if "+" in flags:
                current["preferred"] = desc
    return outputs


def parse_wlr(text):
    outputs = {}
    current = None
    for line in text.splitlines():
        if line and not line[0].isspace():
            name = line.split()[0]
            current = {"name": name, "enabled": None, "current": "", "preferred": "", "modes": [],
                       "source": "Wayland wlr-randr"}
            outputs[name] = current
            continue
        if current is None:
            continue
        line = line.strip()
        if line.startswith("Enabled:"):
            value = line.partition(":")[2].strip().lower()
            current["enabled"] = {"yes": True, "no": False}.get(value)
        elif line.startswith("Make:"):
            current["vendor"] = clean(line.partition(":")[2])
        elif line.startswith("Model:"):
            current["product"] = clean(line.partition(":")[2])
        elif line.startswith("Serial:"):
            current["serial"] = clean(line.partition(":")[2])
        elif line.startswith("Physical size:"):
            size = re.search(r"(\d+)\s*x\s*(\d+)", line)
            if size:
                current["width_mm"], current["height_mm"] = int(size.group(1)), int(size.group(2))
        elif line.startswith("Position:"):
            current["position"] = line.partition(":")[2].strip()
        elif line.startswith("Transform:"):
            current["orientation"] = line.partition(":")[2].strip()
        elif line.startswith("Scale:"):
            try:
                current["scale"] = float(line.partition(":")[2].strip())
            except ValueError:
                pass
        else:
            match = re.match(r"(\d+)x(\d+)\s+px(?:,\s*([\d.]+)\s+Hz)?(?:\s+\(([^)]*)\))?", line)
            if match:
                width, height, refresh, flags = match.groups()
                desc = mode_text(width, height, float(refresh) if refresh else None)
                flags = (flags or "").lower()
                current["modes"].append(desc + (" [current]" if "current" in flags else "") +
                                        (" [preferred]" if "preferred" in flags else ""))
                if "current" in flags:
                    current["current"] = desc
                if "preferred" in flags:
                    current["preferred"] = desc
    return outputs


def parse_kscreen(text):
    config = json.loads(text)
    if not isinstance(config, dict) or not isinstance(config.get("outputs"), list):
        raise ValueError("KScreen did not return an output list")
    outputs = {}
    rotations = {1: "Normal", 2: "Left", 4: "Inverted", 8: "Right", 16: "Flipped",
                 32: "Flipped 90 degrees", 64: "Flipped 180 degrees", 128: "Flipped 270 degrees"}
    for item in config["outputs"]:
        if not isinstance(item, dict) or not item.get("name") or item.get("connected") is False:
            continue
        name = item["name"]
        enabled = item.get("enabled") if isinstance(item.get("enabled"), bool) else None
        entry = {"name": name, "enabled": enabled, "current": "", "preferred": "",
                 "modes": [], "source": "KDE KScreen"}
        if isinstance(item.get("scale"), (float, int)) and not isinstance(item.get("scale"), bool):
            entry["scale"] = float(item["scale"])
        if isinstance(item.get("priority"), int) and item["priority"] > 0:
            entry["primary"] = item["priority"] == 1
        if item.get("rotation") in rotations:
            entry["orientation"] = rotations[item["rotation"]]
        position = item.get("pos") or {}
        if isinstance(position, dict) and "x" in position and "y" in position:
            entry["position"] = "{}, {}".format(position["x"], position["y"])
        size = item.get("sizeMM") or {}
        if isinstance(size, dict) and size.get("width") and size.get("height"):
            entry["width_mm"], entry["height_mm"] = size["width"], size["height"]
        current_id = str(item["currentModeId"]) if item.get("currentModeId") is not None else None
        preferred_ids = {str(value) for value in (item.get("preferredModes") or [])}
        for mode in item.get("modes") or []:
            if not isinstance(mode, dict) or not isinstance(mode.get("size"), dict):
                continue
            size = mode["size"]
            if not size.get("width") or not size.get("height"):
                continue
            description = mode_text(size["width"], size["height"], mode.get("refreshRate"))
            mode_id = str(mode.get("id"))
            is_current = enabled is not False and current_id is not None and mode_id == current_id
            is_preferred = mode_id in preferred_ids
            entry["modes"].append(description + (" [current]" if is_current else "") +
                                  (" [preferred]" if is_preferred else ""))
            if is_current:
                entry["current"] = description
            if is_preferred and not entry["preferred"]:
                entry["preferred"] = description
        outputs[name] = entry
    return outputs


def get_desktop_outputs(session_info=None):
    session_info = session_info or detect_session()
    notes = []
    outputs, error = query_gnome()
    if outputs is not None:
        return outputs, "GNOME/Mutter display configuration", notes
    if error:
        notes.append(error)
    session = session_info["protocol"]
    desktop = session_info["desktop"].lower()
    if "kde" in desktop or "plasma" in desktop:
        out, error = command(["kscreen-doctor", "-j"], timeout=5)
        if out is not None:
            try:
                return parse_kscreen(out), "KDE KScreen", notes
            except (ValueError, TypeError, KeyError) as exc:
                error = str(exc)
        notes.append("KScreen display query unavailable: {}".format(error))
    if session == "wayland":
        out, error = command(["wlr-randr"], timeout=4)
        if out is not None:
            parsed = parse_wlr(out)
            if parsed:
                return parsed, "Wayland wlr-randr", notes
        notes.append("wlr-randr unavailable or unsupported: {}".format(error or "no outputs returned"))
    elif session in ("x11", "ambiguous") and os.environ.get("DISPLAY"):
        out, error = command(["xrandr", "--query"], timeout=4)
        if out is not None:
            source = "X11 xrandr" if session == "x11" else "xrandr (session not confirmed; may be XWayland)"
            if session == "ambiguous":
                notes.append("DISPLAY is set, but the session type is unknown; xrandr could describe XWayland only.")
            return parse_xrandr(out), source, notes
        notes.append("X11 display query unavailable: {}".format(error))
    return {}, "Unavailable", notes


def alias(name):
    # DRM and desktop APIs can name the same HDMI connector HDMI-A-1 and HDMI-1.
    return re.sub(r"^HDMI-A-", "HDMI-", name, flags=re.IGNORECASE).lower()


def match_outputs(connectors, outputs):
    unmatched = dict(outputs)
    connected = [item for item in connectors if item["status"] == "connected"]
    # Pair only if both sides are unique, including when more than one GPU exposes
    # a connector with the same name. Never guess which monitor is which.
    for conn in connected:
        candidate = alias(conn["name"])
        matching_connectors = [c for c in connected if alias(c["name"]) == candidate]
        matching_outputs = [name for name in outputs if alias(name) == candidate]
        if len(matching_connectors) == len(matching_outputs) == 1:
            name = matching_outputs[0]
            conn["desktop"] = unmatched.pop(name, None)
    return unmatched


def physical_size(width, height):
    if not width or not height:
        return UNKNOWN
    try:
        width, height = float(width), float(height)
        if width <= 0 or height <= 0:
            return UNKNOWN
        return "{} x {} mm (approximately {:.1f} in diagonal)".format(
            int(width), int(height), math.hypot(width, height) / 25.4)
    except (TypeError, ValueError):
        return UNKNOWN


def edid_summary(edid):
    if edid["state"] == "valid":
        return "Available: header, length and block checksums passed ({} bytes)".format(edid["size"])
    if edid["state"] == "missing":
        return "Not provided by the kernel (0 bytes)"
    if edid["state"] == "unreadable":
        return "Could not be read: {}".format(edid.get("error", UNKNOWN))
    if edid["state"] == "invalid":
        return "Incomplete or invalid: {}".format("; ".join(edid.get("problems", [])))
    return UNKNOWN


def item_line(label, value):
    return "  {:<21} {}".format(label + ":", value if value not in (None, "") else UNKNOWN)


def screen_lines(conn, number, colour=False):
    edid, desktop = conn["edid"], conn.get("desktop") or {}
    display_name = edid.get("name") or desktop.get("product") or desktop.get("display_name") or "Unknown display"
    code = edid.get("manufacturer")
    if code:
        manufacturer = "{} ({})".format(KNOWN_MANUFACTURERS[code], code) if code in KNOWN_MANUFACTURERS else code
        manufacturer += " — EDID manufacturer"
    else:
        manufacturer = desktop.get("vendor") or UNKNOWN
    serial = edid.get("text_serial") or edid.get("numeric_serial") or desktop.get("serial") or UNKNOWN
    width = desktop.get("width_mm") or edid.get("width_mm")
    height = desktop.get("height_mm") or edid.get("height_mm")
    kind = "Built-in" if conn["internal"] else "Virtual" if conn.get("virtual") else "External / other"
    desktop_state = desktop.get("enabled")
    desktop_style = "good" if desktop_state is True else "warning" if desktop_state is False else "dim"
    edid_style = {"valid": "good", "missing": "warning", "unreadable": "warning", "invalid": "error"}.get(edid["state"], "dim")
    lines = [styled("{}. {} — {}".format(number, kind, display_name), "heading", colour),
             item_line("Kernel connector", conn["full_name"]),
             item_line("Connection type", connector_kind(conn["name"])),
             item_line("Manufacturer", manufacturer),
             item_line("Model / product ID", edid.get("product_code") or UNKNOWN),
             item_line("Serial number", serial),
             item_line("Physical size", physical_size(width, height)),
             styled(item_line("Connection status", "Connected (kernel)"), "good", colour),
             styled(item_line("Desktop status", ("Enabled" if desktop_state else "Disabled")
                       if desktop_state is not None else UNKNOWN), desktop_style, colour),
             item_line("Current mode", desktop.get("current") or UNKNOWN),
             item_line("Preferred mode", desktop.get("preferred") or UNKNOWN),
             item_line("Desktop scaling", "{:g}%".format(desktop["scale"] * 100) if desktop.get("scale") is not None else UNKNOWN),
             item_line("Primary display", ("Yes" if desktop["primary"] else "No") if desktop.get("primary") is not None else UNKNOWN),
             item_line("Orientation", desktop.get("orientation") or UNKNOWN),
             item_line("Position", desktop.get("position") or UNKNOWN),
             styled(item_line("EDID", edid_summary(edid)), edid_style, colour)]
    if edid.get("first_timing"):
        lines.append(item_line("EDID first timing", edid["first_timing"] + " (not necessarily the current mode)"))
    if conn.get("modes_error"):
        modes_status = "Could not be read"
    else:
        modes_status = "{} resolution(s)".format(len(set(conn.get("modes", []))))
    lines.append(item_line("Kernel modes", modes_status))
    unique_modes = list(dict.fromkeys(conn.get("modes", [])))
    if unique_modes:
        choices = ", ".join(unique_modes[:8])
        if len(unique_modes) > 8:
            choices += " (+{} more in report)".format(len(unique_modes) - 8)
        lines.append(item_line("Resolution choices", choices))
    return lines


def desktop_only_lines(name, desktop):
    lines = ["  {}: {}".format(name, desktop.get("display_name") or desktop.get("product") or "Desktop-reported output"),
             item_line("Desktop status", ("Enabled" if desktop.get("enabled") else "Disabled")
                       if desktop.get("enabled") is not None else UNKNOWN),
             item_line("Current mode", desktop.get("current") or UNKNOWN),
             item_line("Desktop scaling", "{:g}%".format(desktop["scale"] * 100) if desktop.get("scale") is not None else UNKNOWN)]
    return lines


def build_summary(connectors, outputs, output_source, unmatched, now, session_info=None, colour=False):
    session_info = session_info or detect_session()
    connected = [item for item in connectors if item["status"] == "connected"]
    external = [item for item in connected if not item["internal"] and not item.get("virtual")]
    warnings = []
    errors = []
    actions = []
    for conn in external:
        name = conn["full_name"]
        state = conn["edid"]["state"]
        if state in ("missing", "unreadable"):
            warnings.append("{}: monitor identification data is {}.".format(name, {
                "missing": "not available", "unreadable": "unreadable"}[state]))
        elif state == "invalid":
            errors.append("{}: monitor identification data is incomplete or failed an integrity check.".format(name))
        if conn["modes_error"]:
            warnings.append("{}: the kernel's resolution list could not be read.".format(name))
        elif not conn["modes"]:
            warnings.append("{}: no resolutions were listed by the kernel at this moment.".format(name))
        elif set(conn["modes"]) == {"1024x768"}:
            warnings.append("{}: 1024 x 768 is the only resolution listed by the kernel; check whether this is expected.".format(name))
        if conn["desktop"] and conn["desktop"].get("enabled") is False:
            warnings.append("{}: connected, but the desktop reports it is disabled.".format(name))
    def title(text):
        return styled(text, "heading", colour)

    lines = [styled("STAR LABS | EXTERNAL DISPLAY DIAGNOSTICS", "title", colour),
             "Version {}  •  {}".format(VERSION, now), "",
             title("SYSTEM & SESSION"), "----------------",
             item_line("Operating system", get_os_name()),
             item_line("Desktop environment", session_info["desktop"]),
             item_line("Display session", session_info["protocol_name"]),
             item_line("Desktop session", session_info["desktop_session"]), "",
             title("OVERVIEW"), "--------"]
    if not connectors:
        lines.append(styled("The kernel's display connectors could not be inspected. Monitor detection is inconclusive.", "warning", colour))
    elif not external:
        lines.append(styled("No external display is currently reported as connected by the kernel's connector list.", "warning", colour))
        if any(c["status"] == "unknown" for c in connectors):
            lines.append(styled("Some connector states are unknown, so detection is incomplete.", "warning", colour))
    elif errors:
        lines.append(styled("{} external display(s) detected; monitor identification data needs attention:".format(len(external)), "error", colour))
    elif warnings:
        lines.append(styled("{} external display(s) detected. Some information needs attention:".format(len(external)), "warning", colour))
    else:
        lines.append(styled("{} external display(s) detected; no clear external EDID or mode-list issue found.".format(len(external)), "good", colour))
    for error in errors:
        lines.append(styled("  ERROR: " + error, "error", colour))
    for warning in warnings:
        lines.append(styled("  WARNING: " + warning, "warning", colour))
    lines.extend(["A detected display can still flicker or blank; this is a snapshot, not a stability test.", "",
                  title("CONNECTED DISPLAYS"), "------------------"])
    if connected:
        for idx, conn in enumerate(connected, 1):
            lines.extend(screen_lines(conn, idx, colour=colour))
            lines.append("")
    else:
        lines.extend(["No connected displays were listed by the kernel.", ""])
    if unmatched:
        lines.append("Desktop outputs without a unique kernel match:")
        for name, desktop in unmatched.items():
            lines.extend(desktop_only_lines(name, desktop))
        lines.extend(["  These may be virtual displays or have ambiguous connector names.", ""])
    lines.append("Desktop details source: {}".format(output_source))
    if output_source == "Unavailable":
        lines.append("Run this from a terminal in the graphical desktop to improve current mode and scaling details.")
    lines.extend(["A DisplayPort label can describe the signal through a USB-C adapter or dock; it does not identify the physical cable.",
                  "", title("SUGGESTED NEXT STEPS"), "--------------------"])
    if not connectors:
        actions.append("Run the script on the affected machine from its graphical desktop session.")
        actions.append("Check whether its graphics driver exposes connectors under /sys/class/drm.")
    elif not external:
        actions.append("Check that the monitor is on and that the correct input is selected.")
        actions.append("Reconnect the monitor cable and, if used, the dock or adapter.")
        actions.append("Try a different cable or compatible port, or test the monitor directly if possible.")
    else:
        if any(c["desktop"] and c["desktop"].get("enabled") is False for c in external):
            actions.append("Open the desktop display settings and enable the connected display if you want to use it.")
        if warnings or errors:
            actions.append("Check the monitor input and reconnect the cable; compare another cable or display input if available.")
            actions.append("If using a dock, compare a direct connection to a compatible display output when possible.")
        else:
            actions.append("If the picture blanks or flickers, note which monitor is affected and when it happens.")
            actions.append("Compare the affected monitor at a different supported refresh rate and, if possible, with another cable.")
        actions.append("Share the report with support along with the monitor make/model, connection setup and symptoms.")
    for idx, action in enumerate(actions, 1):
        lines.append("{}. {}".format(idx, action))
    return "\n".join(lines)


def get_os_name():
    text, _err = read_text(Path("/etc/os-release"))
    for line in (text or "").splitlines():
        if line.startswith("PRETTY_NAME="):
            return line.partition("=")[2].strip().strip('"')
    return UNKNOWN


def append_command(lines, label, args, timeout=5):
    lines.extend([label, "-" * len(label)])
    output, error = command(args, timeout=timeout)
    lines.append(output if output is not None else "Unavailable: {}".format(error))
    lines.append("")


def collect_typec():
    if not TYPEC_ROOT.exists():
        return "USB Type-C class information was not exposed."
    lines = []
    try:
        devices = sorted(TYPEC_ROOT.iterdir())
    except OSError as exc:
        return "USB Type-C class information could not be read: {}".format(exc)
    for device in devices:
        if not device.name.startswith("port"):
            continue
        properties = []
        for prop in ("data_role", "power_role", "port_type", "preferred_role"):
            value, error = read_text(device / prop)
            if not error:
                properties.append("{}={}".format(prop, value))
        if properties:
            lines.append("{}: {}".format(device.name, "; ".join(properties)))
    return "\n".join(lines) or "No Type-C port properties were exposed."


def kernel_log_lines():
    pattern = re.compile(r"\b(drm|edid|typec|type-c|thunderbolt|usb4|dpcd|mst)\b|displayport|display port|link[- ]train|i915|amdgpu|nouveau|nvidia|\bdp aux\b", re.I)
    attempts = []
    for args in (["dmesg", "--color=never"], ["journalctl", "-k", "-b", "--no-pager", "-n", "3000", "-o", "short-iso"]):
        output, error = command(args, timeout=8)
        if output is not None:
            if args[0] == "journalctl" and "No journal files were opened due to insufficient permissions" in output:
                attempts.append("journalctl: insufficient permission")
                continue
            matching = [line for line in output.splitlines() if pattern.search(line)]
            return "Source: {}\n{}".format(args[0], "\n".join(matching[-300:]) or "No matching messages were available.")
        attempts.append("{}: {}".format(args[0], error))
    return "Kernel messages could not be accessed without additional permissions.\n" + "\n".join(attempts)


def build_technical(connectors, desktop_outputs, desktop_source, notes, include_logs, session_info=None):
    session_info = session_info or detect_session()
    lines = ["", "TECHNICAL DETAILS", "=================", "", "SYSTEM", "------",
             "Operating system: {}".format(get_os_name()), "Kernel: {}".format(platform.release()),
             "Hostname: {}".format(platform.node() or UNKNOWN), "Session user: {}".format(os.environ.get("USER", UNKNOWN)),
             "Detected display session: {}".format(session_info["protocol_name"]),
             "Session detection source: {}".format(session_info["protocol_source"]),
             "Detected desktop: {}".format(session_info["desktop"]),
             "Desktop detection source: {}".format(session_info["desktop_source"]),
             "XDG_SESSION_TYPE: {}".format(clean(os.environ.get("XDG_SESSION_TYPE")) or UNKNOWN),
             "XDG_CURRENT_DESKTOP: {}".format(clean(os.environ.get("XDG_CURRENT_DESKTOP")) or UNKNOWN),
             "XDG_SESSION_DESKTOP: {}".format(clean(os.environ.get("XDG_SESSION_DESKTOP")) or UNKNOWN),
             "DESKTOP_SESSION: {}".format(clean(os.environ.get("DESKTOP_SESSION")) or UNKNOWN),
             "DISPLAY: {}".format(clean(os.environ.get("DISPLAY")) or UNKNOWN),
             "WAYLAND_DISPLAY: {}".format(clean(os.environ.get("WAYLAND_DISPLAY")) or UNKNOWN),
             "Desktop display source: {}".format(desktop_source)]
    for label, name in (("System manufacturer", "sys_vendor"), ("System model", "product_name"),
                        ("Firmware version", "bios_version"), ("Firmware date", "bios_date")):
        value, error = read_text(Path("/sys/class/dmi/id") / name)
        lines.append("{}: {}".format(label, value if not error and value else UNKNOWN))
    lines.extend(["", "DISPLAY QUERY NOTES", "-------------------"])
    lines.extend(notes or ["No additional notes."])
    lines.extend(["", "KERNEL CONNECTORS AND MONITOR DATA", "----------------------------------"])
    if not connectors:
        lines.append("No readable DRM connector entries were found.")
    for conn in connectors:
        lines.extend(["", "{}: {}".format(conn["full_name"], conn["status"])])
        if conn["status_error"]:
            lines.append("Status read error: " + conn["status_error"])
        if conn["status"] != "connected":
            continue
        edid = conn["edid"]
        lines.append("EDID: " + edid_summary(edid))
        for label, key in (("EDID version", "version"), ("EDID input", "input"),
                           ("Manufacturing year", "year"), ("Manufacturing week", "week"),
                           ("EDID name", "name"), ("EDID manufacturer code", "manufacturer"),
                           ("EDID product code", "product_code"), ("EDID text serial", "text_serial"),
                           ("EDID numeric serial", "numeric_serial")):
            if edid.get(key):
                lines.append("{}: {}".format(label, edid[key]))
        lines.append("Kernel-reported resolutions (not refresh rates; order does not prove preference):")
        lines.extend("  " + mode for mode in conn["modes"] or ["None available or readable"])
        desktop = conn.get("desktop") or {}
        if desktop.get("modes"):
            lines.append("Desktop-reported modes:")
            lines.extend("  " + mode for mode in desktop["modes"])
        raw = conn.get("edid_raw", b"")
        if raw:
            lines.append("Raw EDID (hex):")
            lines.extend("  " + raw[i:i + 16].hex(" ") for i in range(0, len(raw), 16))
            if shutil.which("edid-decode"):
                out, err = command(["edid-decode", str(conn["path"] / "edid")], timeout=5)
                lines.extend(["Decoded EDID:", out if out is not None else "Unavailable: {}".format(err)])
    lines.extend(["", "DESKTOP OUTPUTS", "---------------"])
    for name, output in desktop_outputs.items():
        lines.extend(desktop_only_lines(name, output))
        if output.get("modes"):
            lines.append("  Available desktop modes:")
            lines.extend("    " + mode for mode in output["modes"])
    if not desktop_outputs:
        lines.append("Desktop output details are unavailable.")
    lines.append("")
    append_command(lines, "PCI GRAPHICS AND DRIVERS (full PCI list)", ["lspci", "-nnk"])
    if os.environ.get("DISPLAY"):
        append_command(lines, "OPENGL INFORMATION (X11/XWAYLAND)", ["glxinfo", "-B"])
    append_command(lines, "USB DEVICES", ["lsusb"])
    append_command(lines, "THUNDERBOLT / USB4 DEVICES", ["boltctl", "list"])
    lines.extend(["USB TYPE-C", "----------", collect_typec(), ""])
    if session_info["protocol"] == "x11" and os.environ.get("DISPLAY"):
        append_command(lines, "XRANDR VERBOSE (X11)", ["xrandr", "--verbose"])
    lines.extend(["DISPLAY-RELATED KERNEL MESSAGES", "-------------------------------",
                  kernel_log_lines() if include_logs else "Omitted by request.", ""])
    return "\n".join(lines)


def save_report(content, output=None, downloads=False):
    if output:
        path = Path(output).expanduser().absolute()
        fd = os.open(str(path), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    else:
        stamp = datetime.datetime.now().strftime("%Y-%m-%d_%H-%M-%S")
        downloads_dir = Path.home() / "Downloads"
        directories = [downloads_dir] if downloads else []
        failures = []
        if not downloads:
            try:
                directories.append(Path.cwd())
            except OSError as exc:
                failures.append("current directory: {}".format(exc))
            if downloads_dir not in directories:
                directories.append(downloads_dir)
        for directory in directories:
            try:
                fd, raw_path = tempfile.mkstemp(prefix="external-display-diagnostics-" + stamp + "-",
                                                suffix=".txt", dir=str(directory))
                path = Path(raw_path)
                break
            except OSError as exc:
                failures.append("{}: {}".format(directory, exc.strerror or str(exc)))
        else:
            raise OSError("No report location was writable. " + "; ".join(failures))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as report:
            report.write(content)
            report.write("\n")
    except Exception:
        try:
            path.unlink()
        except OSError:
            pass
        raise
    return path


def main(argv=None):
    if sys.version_info < (3, 8):
        print("Python 3.8 or newer is required.", file=sys.stderr)
        return 1
    parser = argparse.ArgumentParser(prog="star-display-diagnostics.sh", description="Read-only display diagnostics; saves a private report in the current directory, or Downloads if needed.")
    location = parser.add_mutually_exclusive_group()
    location.add_argument("--output", metavar="FILE", help="save to a new file at this path (will not overwrite an existing file)")
    location.add_argument("--downloads", action="store_true", help="save the report in ~/Downloads instead of the current directory")
    colours = parser.add_mutually_exclusive_group()
    colours.add_argument("--color", "--colour", choices=("auto", "always", "never"), default="auto",
                         help="control terminal colours (default: auto)")
    colours.add_argument("--no-color", "--no-colour", dest="color", action="store_const", const="never",
                         help="disable terminal colours")
    parser.add_argument("--no-kernel-logs", action="store_true", help="omit display-related kernel messages from the report")
    parser.add_argument("--version", action="version", version="%(prog)s " + VERSION)
    args = parser.parse_args(argv)
    print("Checking connected displays and collecting diagnostic information...", flush=True)
    session_info = detect_session()
    connectors = collect_connectors()
    outputs, output_source, notes = get_desktop_outputs(session_info)
    unmatched = match_outputs(connectors, outputs)
    now = datetime.datetime.now().astimezone().strftime("%Y-%m-%d %H:%M:%S %Z")
    summary = build_summary(connectors, outputs, output_source, unmatched, now, session_info)
    terminal_summary = build_summary(connectors, outputs, output_source, unmatched, now, session_info,
                                     colour=use_colour(args.color, sys.stdout))
    technical = build_technical(connectors, outputs, output_source, notes, not args.no_kernel_logs, session_info)
    content = summary + "\n" + technical
    try:
        path = save_report(content, args.output, downloads=args.downloads)
    except (OSError, ValueError) as exc:
        print("\n" + terminal_summary)
        print("\n" + styled("ERROR: Could not save the report: {}".format(exc), "error",
                             use_colour(args.color, sys.stderr)), file=sys.stderr)
        return 1
    print("\n" + terminal_summary)
    print("\n{}\n------------\n{}".format(styled("REPORT SAVED", "heading", use_colour(args.color, sys.stdout)), path))
    print("The report can include monitor serial numbers, your hostname, device identifiers and kernel messages.")
    print("Review it before sharing. The file is created with owner-only read/write permissions.")
    return 0


if __name__ == "__main__":
    sys.exit(main())

STAR_LABS_DISPLAY_DIAGNOSTICS_PYTHON
