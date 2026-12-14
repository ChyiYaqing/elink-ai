import os
import sqlite3
import tempfile
from contextlib import closing
from datetime import date, timedelta
from pathlib import Path


def backup(root: Path, today: date) -> None:
    database = root / "data" / "usage.db"
    copies = root / "backups"
    copies.mkdir(mode=0o700, exist_ok=True)
    name = f"usage-{today}.db"
    with tempfile.TemporaryDirectory(dir=copies) as temp:
        snapshot = Path(temp) / name
        with closing(sqlite3.connect(database.as_uri() + "?mode=ro", uri=True)) as source:
            with closing(sqlite3.connect(snapshot)) as target:
                source.backup(target)
                if target.execute("PRAGMA quick_check").fetchall() != [("ok",)]:
                    raise RuntimeError("SQLite backup failed quick_check")
                target.execute("SELECT 1 FROM accounts LIMIT 1")
        os.replace(snapshot, copies / name)

    cutoff = today - timedelta(days=14)
    for path in copies.glob("usage-????-??-??.db"):
        try:
            day = date.fromisoformat(path.stem[6:])
        except ValueError:
            continue
        if day <= cutoff and path.is_file():
            path.unlink()


if __name__ == "__main__":
    os.umask(0o077)
    backup(Path(__file__).resolve().parent, date.today())
