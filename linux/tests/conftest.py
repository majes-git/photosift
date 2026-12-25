import io

import numpy as np
import pytest
from PIL import Image
from PIL.TiffImagePlugin import IFDRational

from photosift.archiv import Archiv
from photosift.datenbank import Datenbank


def foto(saat: int, zeit="2024:07:01 12:00:00", drehung=1, groesse=(800, 600), gps=True, guete=90) -> bytes:
    r = np.random.default_rng(saat)
    b = Image.fromarray(r.integers(0, 255, (6, 8, 3), np.uint8)).resize(groesse, Image.Resampling.BICUBIC)
    e = b.getexif()
    e[0x010F], e[0x0110], e[0x0112] = "Canon", "Canon EOS 5D", drehung
    x = e.get_ifd(0x8769)
    if zeit:
        x[0x9003] = zeit
    x[0x829A], x[0x829D], x[0x8827] = IFDRational(1, 250), IFDRational(28, 10), 400
    if gps:
        g = e.get_ifd(0x8825)
        g[1], g[2], g[3], g[4] = "S", (IFDRational(33), IFDRational(30), IFDRational(0)), "E", (IFDRational(10), IFDRational(0), IFDRational(36))
    a = io.BytesIO()
    b.save(a, "JPEG", exif=e, quality=guete)
    return a.getvalue()


@pytest.fixture
def archiv(tmp_path):
    q, z = tmp_path / "ssd", tmp_path / "nas"
    q.mkdir(), z.mkdir()
    return Archiv(Datenbank(str(tmp_path / "db")), {"netz:nas/daten": str(z), "uuid:SSD": str(q)})
