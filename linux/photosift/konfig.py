"""Einstellungen dieses Rechners. Sie stehen bewusst nicht in der Datenbank, weil Pfade überall anders lauten."""
import json
import os
import tomllib
from dataclasses import dataclass, field, fields

STANDARDPFAD = os.path.join(os.environ.get("XDG_CONFIG_HOME") or os.path.expanduser("~/.config"), "photosift", "config.toml")


@dataclass
class Konfig:
    pfad: str = STANDARDPFAD
    datenbank: str = ""
    ziel: str = ""
    incoming: str = ""  # unsortierte Dateien, werden nach rohdaten verschoben
    rohdaten: str = ""
    jahresordner: str = "{JJJJ}"
    ereignisordner: str = "{JJJJ}-{MM}-{TT} {Ereignis}"
    schwelle: float = 0.5
    pause: float = 8.0
    parallel: int = 0  # 0 = nach Zahl der Prozessorkerne
    modelle: str = os.path.join(os.environ.get("XDG_DATA_HOME") or os.path.expanduser("~/.local/share"), "photosift", "modelle")
    quellen: list[str] = field(default_factory=lambda: ["/media", "/mnt"])
    passwort: str = ""  # Prüfwert, nie das Passwort selbst
    geheimnis: str = ""
    datentraeger: dict[str, str] = field(default_factory=dict)  # Schlüssel in der Datenbank -> Ordner auf diesem Rechner

    @property
    def faeden(self) -> int:
        return self.parallel or max(1, min(4, (os.cpu_count() or 2) // 2))

    @classmethod
    def lade(cls, pfad: str | None = None) -> "Konfig":
        pfad = pfad or os.environ.get("PHOTOSIFT_CONFIG") or STANDARDPFAD
        k = cls(pfad=pfad)
        if os.path.exists(pfad):
            with open(pfad, "rb") as f:
                d = tomllib.load(f)
            for n in (x.name for x in fields(cls)):
                if n in d and n != "pfad":
                    setattr(k, n, d[n])
        for n in ("datenbank", "ziel", "incoming", "rohdaten", "modelle"):
            if w := os.environ.get("PHOTOSIFT_" + n.upper()):
                setattr(k, n, w)
        return k

    def sichere(self) -> None:
        z = []
        for f in fields(self):
            w = getattr(self, f.name)
            if f.name in ("pfad", "datentraeger"):
                continue
            z.append(f"{f.name} = {json.dumps(w, ensure_ascii=False)}")
        z += ["", "[datentraeger]"] + [f"{json.dumps(a, ensure_ascii=False)} = {json.dumps(b, ensure_ascii=False)}" for a, b in sorted(self.datentraeger.items())]
        os.makedirs(os.path.dirname(self.pfad), exist_ok=True)
        neben = self.pfad + ".neu"
        fd = os.open(neben, os.O_CREAT | os.O_TRUNC | os.O_WRONLY, 0o600)
        with os.fdopen(fd, "w") as f:
            f.write("\n".join(z) + "\n")
        os.replace(neben, self.pfad)
