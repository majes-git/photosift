"""Bündelt Gesichter nach Person. Gegenstück zu Gesichtsbuendelung in Sources/FotoKern/Gesichter.swift."""
import numpy as np

SCHWELLE = 0.45
MINDESTGUETE = 0.25


def gruppen(v: np.ndarray, guete: list[float], fotos: list[int], ids: list[int]) -> list[list[int]]:
    reihe = sorted(range(len(v)), key=lambda i: (-guete[i], ids[i]))
    m: list[list[int]] = []
    f: list[set] = []
    s = np.zeros((max(len(v), 1), v.shape[1] if v.ndim == 2 else 512), np.float32)

    def zuordnen(i: int, neu: bool) -> bool:
        if m:
            a = s[:len(m)] @ v[i] / np.array([len(x) for x in m], np.float32)
            a[[fotos[i] in x for x in f]] = -1  # Zwei Gesichter auf demselben Foto sind nie dieselbe Person.
            k = int(a.argmax())
            if a[k] >= SCHWELLE:
                m[k].append(i)
                f[k].add(fotos[i])
                s[k] += v[i]
                return True
        if neu:
            s[len(m)] = v[i]
            m.append([i])
            f.append({fotos[i]})
        return False

    for i in reihe:
        if guete[i] >= MINDESTGUETE:
            zuordnen(i, True)
    while len(m) > 1:
        n = np.array([len(x) for x in m], np.float32)
        a = s[:len(m)] @ s[:len(m)].T / np.outer(n, n)
        x, y = np.where(np.tril(a, -1) >= SCHWELLE)
        benutzt: set[int] = set()
        for j in np.argsort(-a[x, y]):
            p, q = int(x[j]), int(y[j])
            if p in benutzt or q in benutzt or f[p] & f[q]:
                continue
            benutzt |= {p, q}
            m[q] += m[p]
            f[q] |= f[p]
            s[q] += s[p]
            m[p] = []
        if not benutzt:
            break
        da = [k for k in range(len(m)) if m[k]]
        s[:len(da)] = s[da]
        m, f = [m[k] for k in da], [f[k] for k in da]
    rest = [[i] for i in reihe if guete[i] < MINDESTGUETE and not zuordnen(i, False)]
    return m + rest


def vorschlaege(archiv) -> list[dict]:
    """Unbenannte Gesichter gebündelt; Gruppen, die einer benannten Person ähneln, stehen zusammen und vorn."""
    def lies():
        alle = [z for z in archiv.db.frage("SELECT id,foto_id,person_id,qualitaet,merkmal FROM gesicht WHERE verworfen=0") if z["merkmal"] and len(z["merkmal"]) == 2048]
        return alle, {p["id"]: p["name"] for p in archiv.personen()}

    alle, namen = archiv.db.lies(lies)
    if not alle:
        return []
    v = np.frombuffer(b"".join(z["merkmal"] for z in alle), np.float32).reshape(len(alle), -1)
    offen = [i for i, z in enumerate(alle) if z["person_id"] is None]
    bekannt: dict[int, list[int]] = {}
    for i, z in enumerate(alle):
        if z["person_id"] is not None:
            bekannt.setdefault(z["person_id"], []).append(i)
    frei, vor = [], {}
    for g in gruppen(v[offen], [alle[i]["qualitaet"] for i in offen], [alle[i]["foto_id"] for i in offen], [alle[i]["id"] for i in offen]) if offen else []:
        ids = [offen[i] for i in g]
        mitte = v[ids].sum(0)
        mitte = mitte / max(float(np.linalg.norm(mitte)), 1e-9)
        # Mittel der drei ähnlichsten Gesichter, damit auch verschiedene Lebensalter passen.
        naehe = {p: float(np.sort(v[k] @ mitte)[-3:].mean()) for p, k in bekannt.items()}
        p = max(naehe, key=naehe.get, default=None)
        if p is not None and naehe[p] >= SCHWELLE:
            vor.setdefault(p, []).extend(ids)
        else:
            frei.append(ids)
    r = [{"vorschlag": namen.get(p), "gesichter": [alle[i]["id"] for i in g]} for p, g in vor.items()]
    r += [{"vorschlag": None, "gesichter": [alle[i]["id"] for i in g]} for g in frei]
    return sorted(r, key=lambda g: (g["vorschlag"] is None, -len(g["gesichter"]), g["gesichter"][0]))
