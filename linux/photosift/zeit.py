"""Aufnahmezeiten sind Wanduhrzeiten der Kamera und werden abgelegt, als wären sie UTC (wie in der Mac-App)."""
import re
from datetime import datetime, timedelta, timezone

MONATE = ["Januar", "Februar", "März", "April", "Mai", "Juni", "Juli", "August", "September", "Oktober", "November", "Dezember"]
KURZ = ["Jan.", "Feb.", "März", "Apr.", "Mai", "Juni", "Juli", "Aug.", "Sept.", "Okt.", "Nov.", "Dez."]
TAGE = ["Montag", "Dienstag", "Mittwoch", "Donnerstag", "Freitag", "Samstag", "Sonntag"]
NULL = datetime(1970, 1, 1, tzinfo=timezone.utc)


def datum(t: float) -> datetime:
    return NULL + timedelta(seconds=t)  # geht auch vor 1970


def lang(t: float) -> str:
    d = datum(t)
    return f"{d.day}. {MONATE[d.month - 1]} {d.year}, {d:%H:%M}"


def tag(t: float) -> str:
    d = datum(t)
    return f"{d.day}. {KURZ[d.month - 1]} {d.year}"


def suchworte(t: float) -> str:
    d = datum(t)
    return f"{d.year} {MONATE[d.month - 1]} {TAGE[d.weekday()]}"


def wanduhr(t: float) -> float:
    return t + datetime.fromtimestamp(t).astimezone().utcoffset().total_seconds()


def aus_exif(s) -> float | None:
    z = [int(x) for x in re.findall(r"\d+", str(s or ""))[:6]]
    if len(z) != 6 or z[0] < 1900:
        return None
    try:
        return (datetime(*z[:5], min(z[5], 59), tzinfo=timezone.utc) - NULL).total_seconds()
    except ValueError:
        return None
